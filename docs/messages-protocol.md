# Messages: protocol v1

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
| `docs/messages-api.md` | Carries every object below; enforces the server-side checks marked **[server]** |
| `docs/messages-auth.md` | A session is bound to one account and one device id. Replacing the account key needs a re-authentication less than 5 minutes old. Every way a bound session ends (sign-out, revocation, expiry, a restore) ends its device (auth §7.5); the phone returns as a new device (§5) |
| `docs/messages-storage.md` | `messages.sqlite` stores pins, list chains, commit chains, replay records, failure records and pending or held envelopes (its "Protocol state" tables) in the same transaction as the message they belong to. It owns the file locations of the trust snapshot and handoff records (§14) |
| `docs/messages-operations.md` | The server keeps every device list an account ever published while the account exists, and after deletion while any commit it signed exists or for 90 days, whichever is longer, so chains (§10) and reports (§12) can be checked. Lists hold only public keys |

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
   id hex>.<public key hex>`, `account-key.<account id hex>`, `device-key`, `prekey.<prekey id
   hex>`, `session`, `push-secret`, `snapshot-key`, and `kSecValueData` the raw 32-byte value.
   Plain Dev and Plain use different bundle prefixes and access groups. **[app]**
   Each account key has its own synced item, named by its public key, written once and never
   written over: iCloud Keychain merges two devices' writes to one item by the last one, so a
   single item could end up holding a key the server had already retired, on every device. The
   key that serves is the one whose public key signs the server's list. Older builds
   kept one item per account (`account-key.<account id hex>`): it is still read as one of the
   keys, and written for those builds only while it is empty or holds the key a Start Fresh just
   retired. A Start Fresh deletes the retired key's own item; a key retired another way (a late
   answer settled after a newer Start Fresh) may stay, unused, as the server refuses it for good.
2. The account key is reachable by the app only, never by an extension: no extension needs it, so
   a compromised extension process cannot rewrite the device list. It is `WhenUnlocked` because
   only foreground user actions use it (sign-up, adding or removing a device, replacing it). **[app]**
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
- `device_id`: 16 random bytes made by the device. **[server]** refuses a device id that appears
  in any device row or list history it still holds, of any account (a revoked id does not return
  while anything signed by it can still be checked; random 16-byte ids do not collide).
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
hash  prev_hash              list_hash of version - 1; 32 zero bytes for version 1
u64   issued_at
u8    n                      1..5
n x { id device_id ; key device_key ; u64 added_in }   sorted by device_id, unique
```

`added_in` is the list version in which that device first appeared. `list_hash` =
`SHA-256(DL || sig)`. A replacement's first list (§6) chains to the last list of the old key, so
an account has one chain of lists from version 1, across every key it ever had.

### Publishing [server]

The server accepts a new list for an account only if all hold, in one transaction with a row lock
on the account:

1. `sig` verifies with the account's registered account key (or the new key of a replacement,
   §6).
2. `version` = stored version + 1 and `prev_hash` = the stored list's `list_hash`
   (compare-and-set; a race loses with 409 and the current list).
3. `issued_at` is within 10 minutes of server time.
4. `n` ≤ 5, judged on the new list; device ids unique; no device id that any earlier list of any
   account removed. One version may add devices and remove others.
5. Devices kept from the previous version keep their `device_key` and `added_in`; new devices have
   `added_in` = `version`.
6. The publishing session's device is in the new list, unless the change removes exactly that
   device (Sign Out with the account key present). For an enrollment (an unbound session), the
   device it enrolls is the one new device of the list.

In the same transaction the server revokes the sessions, push tokens, prekeys and queue rows of
removed devices, and enqueues a `device_list` row to every device of every account that shares a
conversation with this one, and to the account's own remaining devices (`messages-api.md` §6).
Every list publication, prekey upload and revocation takes `FOR UPDATE` on the account's
`account_identity` row.
Every bundle transaction takes `FOR SHARE` on the `account_identity` rows of every member (the sender's
included), in account-id order, and holds them to commit, so its audience check (§8) and the
lists it reads cannot change under it, and at every recipient each envelope a removed device got
accepted has a lower queue number than the `device_list` row that removes it. Dormancy is judged at
the transaction's start time (Postgres `now()`). Lock order: `messages-api.md` §5.

A device that signed a list and lost the compare-and-set MUST discard that signed list and never
publish it; it signs a fresh one on top of the current list. **[app]**

### Pinning [recipient, sender]

Per contact account, a device stores: the pinned account key, its state (`tofu`, `verified`,
`changed`), the accepted list (`DL`, `sig`), its version, every earlier accepted list, and for each
device id ever removed from that contact's lists its `removed_at_q` (below).

- **First contact:** fetch the list; check the layout; verify `sig` with the list's own
  `account_key`; pin it as `tofu`. Scanning the Passport code pins as `verified` when the code's
  key fingerprint (§13) matches; a mismatch refuses the add and shows the identity-changed state.
  **[app]** A first contact (a new phone, a reinstall) then compares the
  key with the account's settings record (§9B `trust`). The same key: nothing more (a `verified`
  mark is applied). Another key that the contact's chain (fetched from version 1) shows **before**
  the pinned one: when someone on the account verified it, the pin goes back to the last list that
  key signed and the rest waits as the candidate, `changed`, exactly as if it had just arrived
  (§6), decided before the pin is first saved; a chain that does not verify link by link from
  version 1, or none, holds the pin itself for review (`changed`, its own key the question; it
  signs nothing for a bootstrap); when nobody verified it, the new key goes on, the conversations get the quiet notice, and
  the record takes the new key (`auto`). A key **after** the pinned one: the list is fetched and
  §6's record rule takes it. A verified key no list holds: the whole pin waits as `changed`. The
  same comparison runs whenever the record is applied, so a device that took a key before the
  verified mark reached it holds it again. A pin this device holds as `verified` stays when the
  record names an **earlier** key, verified or not: the later check is the newer one,
  and the device writes it to the record again.
- **A newer list** (from a `device_list` row, a 409 from the server, or a fetch) is accepted only
  if it extends the accepted list's chain: every version from the accepted one up to it is present
  (the device fetches missing ones, `messages-api.md` §4), and each has `prev_hash` = the previous
  one's `list_hash`, same `account_id`, `account_key` equal to the pin, a verifying `sig`, no device
  id that was ever removed, `n` ≤ 5, every kept device with the same `device_key` and `added_in`,
  and every new device with `added_in` = its `version`.
- **Rollback and a server that is behind:** a list with a lower `version` is refused and changes
  nothing. When it is the accepted chain's own list at that version, the server is behind (a
  database restore, operations 7.7): the device keeps its pin, and a 409 `devices_changed` that
  carries such a list excludes the account, shown as "Not delivered to Ana", until the account
  publishes again (below).
- **Forks:** a list that does not extend the accepted chain (same version with other bytes, or a
  `prev_hash` that leads elsewhere) is refused and logged. An honest server publishes one chain
  (compare-and-set above; a losing device discards its signed list), so a fork means the server
  showed a list it never published, or was restored to an earlier point and the account then
  published on top of it. If the server's current chain, fetched from version 1, verifies link by
  link (layout, `prev_hash`, `n` ≤ 5, each `sig` under its list's own key; where the key changes,
  §6 applies and the prompt reads "Ana's identity changed."), leaves the accepted chain at
  some version, and its head is not a list of the accepted chain, the contact moves to `changed`
  (§6) with that head as the candidate, shown as "Ana's devices changed." with Accept and Verify.
  The head MUST NOT hold a device id the accepted chain removed; else it is refused and logged. On
  Accept the candidate chain becomes the accepted one; every device of the old chain that the new
  head lacks is removed (§6 rule 3), and device ids removed in either chain stay refused. The key
  is the one the user knows, so a contact whose pinned key was `verified` stays `verified`.
- **Different account key:** section 6.

### Verification over time [recipient]

Removal takes effect at a place in the queue, not at the moment a device hears of it:

- A device processing a `device_list` row at queue number `q` sets `removed_at_q` = `q` for each
  device that left.
- A list learned out of band (first contact, a 409, a fetch) is used for **sending** at once. Its
  removals are `pending` for **receiving** until the matching `device_list` row arrives, which
  sets `removed_at_q`; a pending removal becomes final 30 days after it was learned (queue rows
  live 30 days). With long keeping (§7 rule 1) rows wait longer, so it becomes final only once the
  device has also read its queue to the end since it learned it, and 182 days after at the latest.
  One that was final when long keeping began stays final.
- An envelope at queue number `q` from device `D` verifies against `D`'s key if `D` is or was in an
  accepted list of the sender and either was never removed, is `pending`, or has `removed_at_q` >
  `q`. The server's ordering (above) puts every envelope `D` legitimately sent before its row.
- `commit` rows follow the same rule at their own queue number.
- The queue can begin again at 1. The client counts how often it has, and stores that count with
  every queue number it keeps (`removed_at_q`, a waiting list's row, a held row). Numbers compare
  by the count first, and a row taken now is later than every stored one (storage S6.7).
- Envelopes that do not come from the queue (the NSE's pushed envelope, a `resend`) verify only
  against the current accepted list. Commits fetched for a **bootstrap** verify against any list
  in the actor's chain (§10 rule 1): they are the conversation's past. Commits fetched outside the
  queue that move a chain the device already holds (a 409 `membership_stale`, a gap, §10 rule 4)
  verify only against the actor's **current** accepted list, and never while the actor is
  `changed`: with no place in the queue, a removal cannot be judged, so a
  removed device (revoked, maybe stolen) never signs one.
- Own account: the app pins its own account key at sign-up or device registration and applies the
  same rules to its own list (`self` envelopes are verified against it), with one difference: a
  server chain that verifies under its own account key but is behind or forked from its own chain
  is adopted without a prompt when the device next enrolls ("Returning", below), because the key
  is its own.

### Adding a device

A new device of an existing account (same Apple Account, so the account key arrives through iCloud
Keychain): sign in (auth spec), make the device key and a prekey batch, sign the list `version + 1`
with itself added, publish the list, then the prekeys. Friends' devices learn of it from the
`device_list` row and show "Ana added a device." Envelopes sent before a sender accepted the new
list never reach it by the queue; the account's history log (§9C) brings them, and everything
before.

A new device without the account key (iCloud Keychain off or wiped) cannot sign a list. Its only
path is replacing the account key (§6).

At the cap of 5, the enrolling phone shows the account's devices and the user picks one to
replace; the same signed list removes it and adds the new device.

### Returning after a session ended

A device id lives exactly as long as its bound session. When the session ends without a list
removal (sign-out without the account key, a revoked or expired session, a restore), the server
marks the device signed out (`messages-api.md` §4): its prekeys are retired, it is dormant for
good and its queue is deleted. Its entry stays in the list until a list removes it.

The phone comes back by signing in and enrolling as a **new** device: a new device id, device key
and prekeys (storage S11.1 rebinds the database and keeps the history). Its enrollment list
(`version + 1` on the server's current list, `POST /v1/devices`) **[app]**:

1. adds the new device;
2. removes every device id the phone had before (kept with its session until the new device is in
   its database) that the server's list holds, so the count does not grow and the cap of 5 cannot
   block a return. A session still bound to one of them can enroll no other way;
3. removes every device id that the phone's own chain removed and the server's list holds again
   (a server that is behind must not bring a removed device back);
4. removes every entry the server marks `signed_out` ("Dormant entries" below).

**Dormant entries** **[app]**. A device that signed out without the
account key, or whose session ended, stays in the list until a list removes it. So entries do
not pile up toward the cap of 5:
- every enrollment list also removes each entry `GET /v1/accounts/{id}/devices` marks
  `signed_out` (rule 4 above);
- at the cap, the enrollment removes the oldest **dormant** entry (no current prekey, §7 rule 5).
  A device in use is never pushed out: with none dormant, setup stops with "Messages is on too
  many devices. Sign out on one you don't use, then try again.";
- Sign Out on a device that holds the account key, when it is not the only device, first
  publishes a list without itself (`PUT /v1/account/devices`); offline, its entry is removed by
  the next enrollment instead. The last device cannot remove itself (a list is never empty).

If the server's chain is behind or forked from the phone's own, the phone verifies it under its
own account key, adopts it, and signs on top of it. If the server's head is signed by a key the
phone does not hold (a restore to a point before the account replaced its key), the phone replaces
the account key again (§6) on top of the server's head; contacts accept once more. Contacts whose chain it leaves see the fork
rule above. Friends see "Ana added a device." and "Ana removed a device." Accepted limit:
envelopes sealed to the old device id that the phone had not yet processed are gone with its
queue; the list shows "Some messages sent while you were away are no longer available." once, when
the phone had been away for more than a day (storage S6.12b).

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
| New list | `version + 1`, without the device | `version + 1`, `prev_hash` = the last old list's `list_hash`, signed by the new key; one device with a **new** device id and device key, `added_in` = version. The replacing phone drops its old device id |
| Server | Revokes that device | Needs a re-auth under 5 minutes old (auth spec); revokes every device of the old list, the replacing phone's old id included, and moves the calling session to the new device id in the same transaction; marks the old key retired; refuses every later list signed by a retired key |
| Friends see | "Ana removed a device." | "Ana's identity changed." in every shared conversation |
| Friends' devices | Accept automatically | A friend nobody on the account verified: accepted automatically, with a quiet notice ("Leo's key changed." and Check Code). A verified friend: state `changed`, no sends to that account and incoming envelopes held, until the user taps Accept or Verify ("Who waits", below) |

### Asking first [app]

A phone that signs in to an account whose list it cannot sign (no account key here, or an old
one) never replaces the key by itself:

1. **Wait.** Setup shows "Setting up Messages" and looks for the key every 2 s for up to 10 s
   (`FixedChoices.messagesAccountKeyWait`). If it comes, the phone enrolls
   as an ordinary new device.
2. **Ask, and keep looking**. When the wait ends
   without it, the phone asks, the same way on the Passport, the Messages list, the intro and
   (as a way to the Passport) Site Comments: "Looking for your messages", "They arrive on their
   own from a device that shares your iCloud Keychain.", and **Start Fresh**, which confirms
   first: "This iPhone won't get your earlier messages. Your other devices are signed out of
   Messages. Friends see that your key changed." While it asks and Plain is in front, it goes on
   looking every 2 s and enrolls by itself when the key comes. The ask is kept with the session
   (`keyAsked`): a return to Plain or a launch shows it at once, and only looks; a new sign-in
   waits again.
3. **Re-authenticate when asked.** The replacement needs a re-authentication under 5 minutes
   old. A sign-in carries one (auth §5.5), so right after signing in nothing more is asked. Later,
   the server answers `reauth_required`; the Passport runs the account's reauth (Apple's sheet,
   or an emailed code) and sends the same replacement again.
4. **The new key reaches iCloud only after the server takes it.** It is made and kept as a
   device-only Keychain item (`pending-account-key.<id>`) until the replacement is accepted;
   only then is it written as an account key (its own item, rule 1), which syncs. Written first, a refused replacement
   would overwrite the real key on the person's other devices. A replacement whose answer was
   lost is recognized on the next try (the server's list holds this device) and the key synced
   then.
5. **The other devices are told why.** Their sessions end with the reason `device_replaced`
   (auth §7.7); they show "Messages was set up on another device. Sign in again to use it here."
   instead of a bare sign-in screen.

### Who waits [app]

Rules 1 to 3 below hold the change for Accept. They apply only to a friend
someone on the account **verified** (scanned or matched their code: the pin's `verified` state, or
`verified` on any key of theirs in the account's settings record, §9B `trust`). For every other
friend, the device takes the candidate at once, as if the user had tapped Accept without a code
(rule 3, unverified): what came from the new key shows, what was left out of goes (rule 2's
resend), and every shared conversation gets one quiet notice row, "Leo's key changed." with
"Usually a new phone. Check their code if you want to be sure." and **Check Code**. No Accept, no
held composer, no list mark. The same holds for "devices changed" (§5 "Forks"), whose notice has
no Check Code. A key a person already accepted on another device (the record names the
candidate's key) is taken here with that choice, verified or not. An `auto` entry is nobody's
choice: it never takes the new key of a friend verified here. The record keeps the choice:
an automatic one is written as `{key, verified: false, auto: true}` and never replaces an entry
someone verified; a device that took a key automatically while such an entry existed holds it again
once it reads the record (§5 "First contact"). A friend verified later (Check Code matches) is
`verified`, so their next change waits.

**Accepted limit.** For an unverified friend, a dishonest server (or anyone
holding the server) can publish a list under a key of its own, chained to the friend's last list,
and this device takes it without asking: messages then go to that key until the friend or the user
notices. The quiet notice is the only signal, as in Signal and WhatsApp. A verified friend is
protected as before: nothing reaches a new key until the user accepts it. The safety number and
Check Code are the proof.

Rules **[recipient, sender]**:

1. A list whose `account_key` differs from the pin, verified by its own key, with a higher
   `version` or as the head of a forked chain (§5 "Forks"; a restore across a replacement can
   put it at a lower version), moves the contact to `changed` and stores the candidate list. It
   never replaces the pin by itself.
2. In `changed`: senders exclude the account from message bundles (the server accepts named
   exclusions, `messages-api.md` §5) and show "Not delivered to Ana" for it. In a DM the message
   instead waits whole until Accept and then goes under its own client id; elsewhere, after Accept
   the sender sends that account alone a copy (a new client id) of each message it was left out
   of in the last 7 days, the user's Accept being the decision to trust the new key with them. While
   none of a group member's devices can take the copy (dormant, or no prekey for now), it is not posted and
   holds nothing behind it: the message keeps "Not delivered to Ana", and within the 7 days the
   copies go, in the chat's order, once that account shows a usable device again (a list with a new
   device, a later envelope, or its bundles). A look at that account's devices counts as a sign only when
   it shows one that can take a copy, as this phone knows the list, the clock and the prekeys, and makes at
   most one try a rest (`FixedChoices.messagesAwayLooks`); a new list, an envelope or an Accept tries at
   once, and a connect what a rest held back. A copy takes that account's later
   copies of the same chat with it, where they wait and were never sealed: out of the queue when it finds
   no device, and behind it, under new client ids, when it is made again. One that was sealed keeps its id
   and its place, since the server may have it, and the earlier one then follows it. Leaving the group
   ends the copies, also for someone who joins again. Incoming envelopes
   that verify against the candidate list are decrypted, stored as `held`, and acknowledged; they
   show only after Accept. Block deletes them.
3. Accept takes the candidate the user was shown, named by its newest list's `list_hash`; when
   another has come since, nothing is taken and the prompt asks about that one. It
   pins the candidate key and list, sets the state to `tofu` (or `verified` after a code
   comparison; a device change on a verified key keeps `verified`, §5 "Forks"), and marks every device of the old list removed (`removed_at_q` = the queue number
   of the row that carried the candidate, or `pending` if it came out of band; the device stores
   that with the candidate). Device ids never
   repeat across a replacement, so no device is both old and new.
4. A list signed by a key that was pinned before and replaced is refused forever (rollback across
   a replacement).
5. Replacing gives no forward link from the old key. That is deliberate: a thief with the old key
   could sign that link too.

Accepted limit: a thief with the account key and a valid session for the account can sign a list
that adds their own device before the owner replaces the key. Friends see "Ana added a device".
The server's session check (auth spec) and that visible row are the defenses; the safety number
(§13) is the proof.

### 6A. Another device lets a new one in

A phone without the account key (another Apple Account, or iCloud Keychain off) gets it from a
device of the account that has it, by a scan. The server relays bytes it cannot open (wire §4D).

1. **The new device** (an unbound session) makes `join_id` (16 random bytes), a 32-byte secret
   `S`, a one-time X25519 key `En`, and the device key `Dn` it will enroll with (kept with the
   session, so enrollment reuses it). It registers `{join_id, kind, commit}`, `kind` 1 (iPhone) or
   2 (iPad), `commit` = SHA-256(`label("plain.devicejoin.commit.v1")` ‖ `join_id` ‖ `En.pub` ‖
   `Dn.pub` ‖ `kind`).
2. **The code** is the text `plainjoin1:` and unpadded base64url of `account_id` (16) ‖ `join_id`
   (16) ‖ `S` (32) ‖ `En.pub` (32) ‖ `Dn.pub` (32) ‖ `kind` (1), as a QR code read only by Plain's
   scanner. `S` and `En` travel only through the camera. A new code replaces it 30 s before its 10
   minutes end; the one replaced stays readable.
3. **The old device** (bound, in the current list) refuses another account's code, reads the
   join (`kind`, `commit`, `at_cap`), recomputes the commitment from the code it scanned and
   refuses a mismatch, refuses at the device cap, asks ("Let another iPhone in?"), and after Face
   ID or the passcode seals with HPKE PSK mode (RFC 9180): suite DHKEM(X25519, HKDF-SHA256),
   HKDF-SHA256, ChaCha20-Poly1305; `psk` = `S`; `psk_id` = `label("plain.devicejoin.psk.v1")`;
   `info` = `label("plain.devicejoin.v1")` ‖ `account_id` ‖ `join_id` ‖ `Dn.pub` ‖ `En.pub`; empty
   AAD. The plaintext is the account key's seed (32) ‖ its accepted list's `version` (u64) ‖ that
   list's `list_hash` (32). It answers once.
4. **The new device** reads the answer (reading does not consume it), opens it, and requires the
   seed's public key to sign the server's head list, and that head to be the sealed checkpoint or
   a list chained after it link by link (`devices/history`), so a server replaying an older list
   is refused. It keeps the seed **on this device only** (`local-account-key`, marked joined; never
   in this Apple Account's iCloud Keychain) and enrolls with `POST /v1/devices` like any new
   device; every enrollment with that key checks the chain again, the same key arriving from
   iCloud Keychain meanwhile included. A failure ends the join as `failed` and shows a new code;
   a list that could not be read (no answer, a limit, a 5xx) keeps the answer for the next look.
5. **History stays with its key.** A device seeds the history log (`history_seed`) only under a
   key it made or got from its own iCloud Keychain; under a joined key it uploads none of the
   messages it held before.
6. **Sign Out** of a device holding a joined key deletes it from the Keychain (after a question)
   before Sign Out returns, whatever is still to send. The sign-out's removal from the list and
   its settings left over (sealed only as they go) use a copy held in memory for that launch
   only: offline, or quit first, they are dropped, and the device's entry goes at the account's
   next enrollment. Its leftovers that are sealed already (history records, forgets, the saved
   name) need no key: they wait on disk with the pending sign-out, as any device's, and go with
   its session whatever list the server shows ("A joined phone's leftovers", below). Every other erase of
   the session (a sign-out finished at launch, a switch to another account) deletes it too.
   A Start Fresh on this device keeps its new key device-only too (marked made, with the key it
   replaced); a late copy of the replaced key in iCloud Keychain sits beside the new key's own
   item and never displaces it, and if that item is missing the device writes it back. A joined key that still signs the list is written over only after the server takes the
   replacement: a refused Start Fresh leaves it, and once setup finishes with the account's key,
   the refused key leaves the pending and local slots but is kept apart (`keptAccountKey`) until
   it is promoted or the account is deleted, since the server may still hold it
   (`aRefusedStartFreshKeyIsKeptApart`). A new key goes to iCloud Keychain only once a list read at
   that moment is signed by it (another phone may have started fresh since the server's yes);
   a newer key another phone wrote meanwhile keeps its own item, and the list says which serves.
   A pending key that does not sign the list is sent again until the server says which it is:
   refused as retired (`bad_signature` on the device's own list), a new key is made, but only
   when the lists show it retired (the history holds a list it signed, and the head, newer, is
   signed by another key): the refusal is not signed, and the key may be the account's only copy,
   so without that it stays pending. Even then the refused key is never deleted: it becomes the
   phone's own copy, which stays until the new key lands and a list read then is signed by it
   (the lists are the server's, and a head signed by a key the server made could claim the
   retirement). An older copy only this phone holds (an earlier Start Fresh's, not in iCloud
   Keychain) gives way to it only when the lists show that key retired too. A server that
   shows no list to a device holding such a key (or a pending one) is refused: no first key is
   made over it.
   A Start Fresh whose answer was lost, or came
   after Sign Out, is settled by the sign-out with its token before the session ends: the key
   that signs the list goes to iCloud Keychain, and without an answer the sign-out waits for its
   next try. A key the list is not signed by proves nothing (the Start Fresh may still be on its
   way to the server and land before the sign-out), nor does a session that can no longer ask:
   the key stays on the phone until the account signs in there again. That enrollment uses it
   if it signs the list, and drops it only after publishing a list of its own: the server takes
   each list only on the one before, so an older Start Fresh can no longer land. That holds only
   for an honest server: any key made here that iCloud Keychain lacks (pending, or this
   device's own copy) may have been taken by the server, sent or not: whether it was sent is
   never asked, since a note of the send in the app's folder would go with a reinstall while
   the Keychain keeps the key, and an older build kept none. Such a key survives an enrollment
   under any other key, since a replayed list and a made-up yes cost the server nothing; lists
   showing it retired never decide it spent either (a server can sign one with a key it made).
   When this device's own copy must take another key, such a key is kept apart first, in its
   own item named by its public key (`keptAccountKey`, app-only, this device only); it is never
   written over, serves again if a list it signs comes back, goes when it is promoted to iCloud
   Keychain, and otherwise only with Delete Account. A refusal is the server's word too: an
   enrollment under another key moves such a key out of the pending and own slots into its
   kept item, so it never passes for the account's key there. A pending key sent again on a list another key signs names no replaced
   key (which send lands is unknown): a replay of its first list never retires a newer key in
   iCloud Keychain. On the old device, a second Allow after a lost answer that hears "used" or
   "gone" waits for the new device in the list like the first, since the key may have gone. A joined phone's leftovers, sealed before Sign Out deleted its key, go
   whatever list the server shows (none is read for them): sealed under that key, a device under
   another key skips them, and a list could be replayed or made up. They go only on a final
   refusal (a 4xx other than 408, 426 and 429) or an answer that ends the token or the account;
   no answer, a 5xx or one that cannot be read keeps them for the next try. Settings and the
   profile, which the phone writes with the key it still holds, go only while the list shows
   that key; an older list signed by another key is a replay and they wait. A joined key leaving
   a phone (Sign Out, a removal or a replacement elsewhere) is noted on disk before the
   session's token goes, and the note stays until the key is gone: a locked phone finishes it
   at the next start, and no session of that account starts meanwhile. Not covered: a note
   that cannot be written while the key cannot be deleted either (a full disk on a locked
   phone); the key then stays on the phone. Promoting the
   key that signs the list never drops a different pending key. No list, or an account the
   server says is gone, proves nothing either: the keys stay on the phone. A transient failure
   reading the list that checks a delivered join answer keeps the answer; it opens again later. A
   replacement elsewhere deletes this device's copy when another device holds it too (a
   joined key; a made key iCloud Keychain holds); a made key iCloud Keychain lacks may be the
   account's only copy and stays. A removal elsewhere deletes a joined one. Both act on the
   server's unsigned reason, on purpose: a lost phone keeps no key, a joined key is still on the
   device that let this one in, and a server could retire the key by itself anyway. A joined key whose list no longer chains from its checkpoint
   is not used, and setup asks again; the key stays (a replay proves nothing against a key the
   scan sealed), so the real list later sets the phone up with it, with no new scan. If iCloud
   Keychain holds the same key, the list is refused.
   The checkpoint stays with the session either way, kept with the key it came for, and is
   checked whenever enrollment signs with that key, however it came; only a newer scan replaces
   it. A removal or a replacement elsewhere drops it at once, before the key's own delete, which
   a locked phone cannot do yet: without its checkpoint a joined key serves no later sign-in
   (setup deletes it as an orphan), whatever became of its note. The session's end is written
   before its token goes; when it cannot be (a full disk), the token stays, so the next start
   hears the same answer and finishes it. A session found without its token and without a
   recorded end drops its checkpoint too. Enrollment builds on no list it cannot check: a head not signed by the key it names, or
   for another account, is refused before any key signs a successor to it. Under a checkpoint
   the account has a list: a server showing none is refused, and no
   first list is signed. An enrollment whose answer was lost takes a list with this device in
   it only if a key this phone holds signs it and it passes that key's checkpoint. A pending
   Start Fresh key is kept with the key it replaces from the moment it is sent; whichever path
   later finds it in the list retires that key in iCloud Keychain and moves the older builds'
   item off it. A new install drops the deleted install's settled copies (a joined key; a made key iCloud
   Keychain holds) and keeps a key only that phone holds. Ending a session never drops an unsettled key (a pending key, or a made
   key iCloud Keychain does not hold), even when the sign-out could not be kept on disk.
   A copy is "made" only while a marker names its own public key, so a Start Fresh interrupted
   between its writes leaves a copy that reads as joined. A list read right after the server
   took a Start Fresh key that the new key does not sign (a replay, a broken signature) keeps
   the key pending. A sign-out's leftovers keep the public key they were made under and are
   written under that key alone; settings and the profile go up only while the list is still
   signed by it. Without a pin, no key is guessed among several in iCloud Keychain.
   A session's codes end with the session (`join_ended` `cancelled`); a code already answered
   outlives renewals until it is read or expires; a failed renewal keeps the code on screen and
   keeps looking for its answer; every code's life counts from when its request went out.

The server can see that a join happened; it cannot open or forge an answer (no `S`, no `En`
private key), pass off an older list (the checkpoint), or add a device (the list is signed by the
account key). A photographed code is useless without `En`'s private half. Someone with only the
email inbox can show a code, but gets the key only if the person scans it with their own device
and allows it.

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
   equals the previous `not_after` (a window holds `not_before` ≤ t < `not_after`); the first starts at registration. Whenever the app runs
   (launch, background refresh), it signs and uploads windows until 5 lie ahead. Pre-made future
   prekeys weaken nothing: a thief who reads them has the device key too. **[app]**
   - **Long keeping.** A device whose server said yes to `keep_long` (`messages-api.md` §6) keeps 27
     windows (the current one and 26 weeks), so a phone that is away for months stays reachable.
     Prekeys that wait long are made anew: about once a week the device replaces those whose window
     starts more than 15 days ahead, with new keys for the same windows, and deletes an old private
     key only once the server has answered the upload that replaces it. Without the yes it keeps 5.
     Every upload asks, and a week without one asks by itself. The first 5 windows are seen to
     before the connect, as for every device; the rest after it, behind texts that wait. What was
     promised once is kept for: a yes taken back ends new far windows, and no key or row before its
     time. While the answer to an ask is not known, the device keeps keys as with a yes, and goes on
     so if the next answer is a no: the lost one may have been a yes.
   - **Pending before upload**. New prekeys are recorded first, with
     their signed bytes, as pending (storage `own_prekey.state` 3). An upload without an answer
     is retried with the same bytes, which the server takes as a no-op (rule 2's identical
     prekey), never with new keys for windows the server may already hold (refused as
     overlapping until those windows pass, up to 35 days without refresh). A final refusal drops
     the keys that were never sent before; one of an earlier try may be with the server. A key that is to replace another waits beside it (state 4), and its batch is
     sent again whole: the server stores an upload whole or not at all, so `bad_window` drops the new
     keys and leaves the old ones, for another week. After any other refusal both stay, and the
     batch goes again later. An enrollment keeps its prekeys with the session until its answer is
     known, so an enrollment accepted while its answer was lost records the prekeys the server
     holds. Private prekeys in the Keychain that no row records are deleted at each upkeep.
   - **Background refresh.** iOS wakes Plain about daily (`BGAppRefreshTask`,
     `FixedChoices.messagesBackgroundRefresh`) to run this rule while Plain is not opened, so a
     phone left alone for weeks stays reachable. The same wake then collects what waits in the
     queue (storage S6.12a). iOS decides when a wake comes, and sends none to an app that was
     force-quit, or that nobody opens for long: a wake is help, never a promise.
2. The server stores signed prekeys, refuses any whose signature, owner or window length is wrong
   or whose window overlaps an existing one of the same device (but for a replacement more than 14
   days ahead, `messages-api.md` §6 "Long keeping"), and returns for each device the
   prekey whose window contains server time and the next one. **[server]**
3. A sender seals to the prekey whose window contains **server time**, as the app measures it
   (its own clock corrected by the offset of the server's `Date`), so a clock off either way picks
   the window the recipient means; before any server time is measured, its own clock. With no
   window containing it, the earliest window that starts at most 10 minutes ahead
   (`MessagesRules.prekeyClockAllowanceMs`; the same 10 minutes rule 4 lets a bundle use a window
   early): a phone a few minutes slow, or a recipient whose clock runs ahead of the server's,
   still reaches a device that just enrolled, whose first window starts at its own now. The own
   clock is asked first; server time and the allowance only add a window, device by device: a
   device that either clock reaches gets its copy. Never an expired window, never one further ahead; the recipient
   already holds the private keys of its windows ahead. A sender MUST refuse a prekey
   whose signature does not verify with the device key from the accepted list, whose
   `account_id` or `device_id` disagree, or whose `list_version` exceeds the accepted list version
   (it fetches the list first). A member none of whose devices has a usable prekey now is never
   left out and the message is never failed for it: the sender fetches that member's bundles
   again and, still none, keeps the message queued ("Sending") and tries again with backoff.
   **[sender]**
   In a chat of two a message waits the same way when none of the other person's listed devices
   can take it, dormant ones included (rule 5): nothing goes to the sender's own devices alone. It
   says "Waiting to send", has no end, and goes by itself, in order, once a device of theirs has a
   current prekey (storage S6.16). In a group the message goes on without them (§6 rule 2). **[app]**
4. **Stale limit and retirement.** A prekey is `active` until the server retires it. A server job
   (every minute) retires each prekey whose `not_after + 10 min` has passed, and a list update
   retires every prekey of a removed device. Retiring is one transaction that takes `FOR UPDATE` on
   the prekey's row, sets `retired_at`, and records `watermark` = the owning device's current
   `last_q`. Every bundle transaction takes `FOR SHARE` on the rows of the prekeys it uses and
   refuses retired ones (409 `prekey_stale`), and refuses prekeys whose `not_before − 10 min` has
   not arrived or whose `not_after + 10 min` has passed, by its own clock check, so a stalled
   retirement job cannot stretch a prekey's life past rule 6's hard limit. So every envelope ever sealed to a prekey has a queue number ≤ its `watermark`, and
   nothing is sealed to a prekey more than 7 days and about 11 minutes after its window opened.
   **[server]**
5. **Dormant devices:** a device with no active prekey whose window contains server time is
   dormant. It is not required in message bundles, and senders skip it. Its queue keeps what it
   already has. The server sends no row when a dormant device comes back with new prekeys: a
   sender that waits for it asks `GET /v1/accounts/{id}/devices`.
   What answers show of an account's devices and prekeys counts in the order they were asked for, not
   in the one they arrive in: an answer to an earlier ask than the newest one taken changes none of it.
   Where what the newest one said was forgotten meanwhile, the earlier one serves once and the next use asks again.
   Its list still goes through §5. **[app]**
6. **Deletion.** The queue page (`messages-api.md` §6) lists this device's retired prekeys with
   their watermarks. A device deletes its private prekey P once it has committed or recorded
   (§11) every row up to P's `watermark`. No clock is involved. Hard limit: P is deleted 30 days and
   1 hour after its `not_after`, whatever the server says, because queue rows expire after 30 days
   and retirement runs every minute. With long keeping, rows live 182 days and the hard limit is
   182 days and 1 hour; and since the page lists such an old prekey only while rows sealed to it may
   wait, a device that has processed every row up to a page's `head` also deletes each prekey whose
   `not_after` is more than 1 hour before that page was read. **[app]**
7. The NSE never deletes or creates prekeys.
8. A revoked device's prekeys are retired with it, and the server accepts no new prekey from a
   revoked device (its sessions are gone). With a malicious server this holds only as far as §5's
   revocation does.

Forward secrecy, honestly: a stolen device key and prekeys open what was sealed to the prekeys the
device still held: at most about 27 weeks for a phone that was away; for a phone in use, usually the
current week; and, with an honest server, nothing after the device is revoked. Without long keeping
it is at most about 6 weeks (a window of 7 days plus up to 30 days of undelivered rows). There is no per-message healing; the app says so.

## 8. Envelopes

### Classes and `notify`

The complete matrix. Any kind, class and `notify` combination not in it is `malformed`
**[recipient]**; the server, which sees only class and `notify`, refuses pairs outside the
class's allowed set with 400 **[server]**.

| Kind (§9) | Class (`u8`) | Allowed `notify` | Queued | Audience the server enforces |
|---|---|---|---|---|
| `text`, `card`, `media`, `file` | `message` (1) | `normal`, `ping` | yes | every required device (below) |
| `reaction` | `message` (1) | `quiet`, `none` | yes | every required device |
| `unsend` | `control` (2) | `retract`, `none` | yes | any subset of member devices |
| `edit`, `receipt`, `group_meta`, `profile`, `resend_request`, `resend` | `control` (2) | `none` | yes | any subset of member devices |
| any kind above except `resend_request` and `resend`, and `sync` | `self` (3) | `none` | yes | the sender's own devices only |
| `typing` | `ephemeral` (4) | `none` | no, open streams only | any subset of member devices |
| unknown kind | `message` | `normal`, `none` | yes | as `message` |
| unknown kind | `control`, `self` | `none` | yes | as its class |

`notify` (`u8`): `none` 0, `normal` 1, `quiet` 2, `ping` 3, `retract` 4. The sender sets it per
recipient: `ping` when the text mentions that account or the reply target is that account's
message; `quiet` to the author of a reacted-to message for a reaction that adds (`remove` false), and `none` to everyone else and for a removal (a removal never shows); `retract` to
every recipient of the original that got `normal` or `ping`.

**When `ping` stands [recipient].** A recipient keeps `ping` only if (a) the header's reply target
names the recipient's account, or (b) in a group, one accepted set of mentions names it: the
body's `mention_ranges` (§9 "Mention ranges") and, from a `text` body whose `mentions` holds the
recipient's account id, each `@` + the recipient's current handle its `text` spells (matched ASCII
case-insensitively, preceded by the start of the text or a character outside `[a-z0-9._]`, and
followed by the end of the text or a character outside `[a-z0-9_]`; a trailing `.` ends the
mention, a `.` followed by a letter or digit does not), validated together (supplied ranges first
where they overlap, never inside an `https://` address), and one of them names the recipient with
words that are its current shown name, its bare handle or `@` + its handle (without case, after
NFC). In a DM no mention keeps `ping`. Otherwise
`ping` is treated as `normal`. The NSE runs the same rule with the snapshot's `self_handle` and
`self_name` and its conversation's kind. A recipient never raises a value.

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
u32   body_len               1..15000 (1..21000 for resend)
hash  body_hash              SHA-256 of the body bytes
```

`H` is 200 bytes, or 232 with a reply target. `ephemeral` envelopes carry the same header.

### Signing and sealing [sender]

1. `S` = `label("plain.envelope.v1") || H`. `sig` = Ed25519(device key, `S`).
2. `P` = `H || body || sig`, then zero bytes up to the smallest bucket ≥ `len(P)`. Buckets: 256,
   512, 1024, 2048, 4096, 8192, 16384 bytes, and 32768 for `resend` only. The body limits (15,000
   bytes; 21,000 for `resend`, whose base64 copy of a 15,000-byte body plus metadata needs about
   20,300) keep every valid envelope inside its bucket.
3. HPKE (RFC 9180) base mode, suite `DHKEM(X25519, HKDF-SHA256)` / `HKDF-SHA256` /
   `ChaCha20Poly1305` (ids 0x0020, 0x0001, 0x0003; CryptoKit
   `HPKE.Ciphersuite.Curve25519_SHA256_ChachaPoly`), single-shot, to the recipient device's
   prekey:
   - `info` = `label("plain.hpke.v1") || recipient_account || recipient_device || prekey_id`
   - `aad` = empty
   - output: `enc` (32 bytes) and `ct` (`len(P)` + 16 bytes).
4. One fresh HPKE context per envelope. Never reuse `enc`.

Why sign the plaintext, then seal: a report must prove what
the sender wrote, and only a signature over the plaintext can do that without revealing keys
(§12); and a pushed envelope must carry no identifier in the clear, so the
header travels inside. Signing the recipient device and prekey id stops a recipient from
re-sealing a signed message to someone else as if the sender had sent it to them.

### Opening [recipient]

In this order; the first failure decides (§11 says what each failure does):

1. Find the private prekey for the outer `prekey_id`. Missing: `undecryptable`.
2. HPKE open with the same `info`. Failure: `undecryptable`.
3. Parse `H`; check `protocol_version` = 1; read `body_len` bytes of body and 64 of `sig`; every
   remaining byte MUST be zero and `len(P)` MUST be a bucket size. Failure: `malformed`.
4. Bindings: `recipient_account`, `recipient_device`, `prekey_id` are this device's;
   `SHA-256(body)` = `body_hash`; `membership_version` is at most 2^53 − 1 (the JSON
   limit of §9); and, when the envelope came from the queue, `conversation_id`,
   `sender_account`, `sender_device`, `client_id` and `class` equal the queue row's cleartext
   fields, and `notify` equals the row's, except that a row may carry `normal` where the header
   says `ping` (the server's ping cap may lower it, never raise it); for an `unsend`, the body's
   `target_seq` equals the row's `retract_seq`. Failure: `malformed`.
5. Sender device: in the sender account's accepted list (own list for `self`), contact state
   `tofu` or `verified`. Not in the list: fetch the list and retry once (§5); still missing:
   `unverified`. Contact in `changed` and the device is in the candidate list:
   `held`.
6. Verify `sig` over `S` with that device key. Failure: `forged`.
7. Time: `sender_ts` ≤ now + 10 min and ≥ now − 61 days (213 with long keeping, §11). Failure: `stale`.
   The second edge is checked when the row comes, also for an envelope that then waits, and not
   again at its re-check.
8. Replay: `(sender_account, sender_device, client_id)` not already recorded. Failure:
   `duplicate`.
9. The body parses under §9's JSON rules; kind, class and `notify` are in the matrix above;
   `self` only when `sender_account` = own account; kind-specific checks (§9: edit and unsend
   windows, the author of the target). Failure: `malformed`. The checks that need the stored
   target (windows, counts, the target's author and kind) run where the effect is applied
   (storage S6.6): there the envelope is consumed, its replay record is written, and an effect
   that fails them is dropped.
10. Membership (§10): `membership_version` and `membership_hash` equal the version of this
    device's receive chain that covers the row's `seq`, and the sender is a member there. Failure: `not_member` or
    `membership_fork`.
11. Commit the message and the replay record in one database transaction.

### Opening in the NSE [ext]

**Clear pushes** (`k` = `c`, filtered, entitlement only) carry no envelope. The NSE looks up the
conversation whose push ref (recomputed from the snapshot's conversation ids and this device's
push secret) equals `r`; if none matches, it changes nothing. Otherwise it removes the delivered
rows with that `thread-id` whose `s` ≤ `rs`, applies `aps.badge`, and returns empty content.

For every other push the NSE has no history and never writes, and it fetches no list to judge a
push, so it runs a reduced procedure against the trust snapshot (§14) and shows content only if every step passes;
any failure shows the passive generic "New message" with no sound:

1. Steps 1 to 3 above, with the prekey from the shared Keychain. The envelope comes from the
   push's `e`, or, when it carries `f`, from one fetch of that row of its own queue; if the fetch
   fails, a message push shows the generic row and a clear or unsend push changes nothing.
2. Step 4 for the fields it knows (`recipient_account`, `recipient_device`, `prekey_id`,
   `body_hash`).
3. The sender account is a snapshot contact in `tofu` or `verified`, not blocked; the sender
   device is in the snapshot's list for it (or the snapshot's own list for `self`); `sig`
   verifies.
4. Step 7 (time).
5. The conversation is in the snapshot, `accepted`; `membership_version` and `membership_hash`
   equal the snapshot's; the sender is a member there.
6. The push's `r` equals the ref recomputed from the decrypted `conversation_id` and this
   device's push secret (`messages-api.md` §13). Else generic.
7. `sender_ts` is at most 7 days old (alerts expire after 7 days). Else generic.
8. The kind is `text`, `card`, `media`, `file` or `reaction` in class `message`, or, for a filtered
   unsend push (`k` = `x`), `unsend` in class `control` with `notify` `retract`, fetched from its own queue row when the push
   carries `f` (`messages-api.md` §6, the only fetch of this procedure); the matrix holds.
   Other kinds are never shown.
9. **Unsend** (filtered pushes only, notifications spec §5): the NSE removes the conversation's
   rows that show the unsent message. It rebuilds the row from `previous` only when
   `previous.sender` is the unsend's own sender (a sender can vouch only for its own words) and
   `previous.seq` is above the push's `rs`; the row reads "<sender's name>: <previous text>",
   passive and silent. In every other case it removes the row. It returns empty content.
10. No replay record. Accepted limit: a server that replays an old push (within rule 7's 7 days)
    can bring back a row the user dismissed, with that old text. The app runs the full procedure
    on the same envelope from its queue.
11. **The receipt.** Once the notification is handed to iOS, a `text`, `card`, `media` or `file`
    that passed every step is answered with a `delivered` receipt (§14 "The notification
    extension's receipt"). A `countdown_change` is not: it shows no message.

### Sizes and limits

| Item | Limit | Checked by |
|---|---|---|
| Body | 1 to 15,000 bytes (UTF-8 JSON); `resend` up to 21,000 | sender, recipient |
| Plaintext `P` | one of 7 buckets, 256 to 16,384 bytes; 32,768 for a `resend` only | recipient |
| `ct` | bucket + 16: 272, 528, 1040, 2064, 4112, 8208 or 16400 bytes; 32784 only in a `control` bundle of exactly one envelope (a resend). Any other length is refused | server, recipient |
| Envelopes per bundle | 160 (5 devices × 32 members) | server |
| Devices per account | 5 | server, recipient |
| Members per group | 32 | server, recipient |
| Bundle request | 4 MiB (`messages-api.md` §5) | server |
| `ephemeral` envelope | bucket 512 only (`ct` 528 bytes) | server |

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
- Strings MUST be NFC; senders strip C0 and C1 controls (except U+000A) and the bidi controls
  U+061C, U+200E, U+200F, U+202A to U+202E and U+2066 to U+2069, and recipients do the same before
  display. Length limits count Unicode scalars after that. "One grapheme" (reactions) uses the
  platform's extended grapheme clusters; the 32-byte cap bounds any disagreement between Unicode
  versions, and a recipient that sees more than one shows the first.

| `t` | Members (all lengths in Unicode scalars unless bytes) | Rules |
|---|---|---|
| `text` | `text` (1 to 4,000), `mentions` (optional list of account ids, at most 32: only those whose `@handle` the text spells), `mention_ranges` (optional, below), `countdown` (optional, below), `countdown_change` (optional, below; a change carries no `mentions` and no `mention_ranges`) | |
| `card` | `url` (https, ≤ 2,048 bytes); optional: `title` ≤ 300, `caption` ≤ 1,000, `author` ≤ 100, `handle` ≤ 100, `image` (attachment ref), `video` (bool), `duration_ms`, `pages`, `text` ≤ 4,000; `mention` (object, optional): optional `page` (string) | Platform comes from the recipient's own URL recognizer, never from the body. A `card` with only `url` (and `text`) is a card still being built. **[app, NSE]** A card is a mention card only when its `url` is a Site Comment link, `mention` is an object and the conversation is an accepted DM (no request, sender not blocked); otherwise it is an ordinary card. `page` is used only when it is a string, `https`, at most 2,048 bytes, with no user name, password or fragment, on the card's comment host; otherwise it is ignored. A wrong type inside `mention` never makes the body `malformed`. `userInfo` of its notification never holds the page |
| `media` | `items` (1 to 10 attachment refs; a photo's may carry `later`, below); optional `text` ≤ 4,000 | Photos and videos, in the order picked; `text` is the caption |
| `file` | `file` (a file ref, below); optional `text` ≤ 4,000 | One document a message. A build before `file` shows it as "This message needs a newer version of Plain." (the unknown-kind rule above): files never ride in `media`, whose items an older build would refuse as `malformed` |
| `reaction` | `target` (client id), `target_author` (account id), `emoji` (one grapheme, ≤ 32 bytes, an emoji: a single one, a skin tone, a ZWJ sequence, a flag or a keycap, `ReactionEmoji`; a first grapheme that is not an emoji is `malformed`), `remove` (bool), `answer` (optional: `in`, `late` or `out`, below) | The target is the message of this conversation with that author and client id (client ids are unique only per sender) |
| `edit` (its bundle, and a `reaction`'s, MUST include a `self` envelope to the sending device: every device applies these from its queue, in `seq` order) | `target`; `mode` (`text`, `card_data` or `object`); for `object`: the members under "A photo that comes later" below, and its rules in place of these; for `text`: the new `text` (of a `text` message, or the caption of a `media` or `file` message; **[app]** a caption is edited only where one was sent); for `card_data`: the card's optional members above, and `url` | Only the target's sender account and the target's conversation. `text`: within 15 min of the target's `sender_ts` (by the edit's own `sender_ts`), at most 5, applied in conversation `seq` order (a `text` edit with a lower `seq` than a `text` edit already applied changes no text, and still counts toward the 5; storage S6.6). `card_data`: once per target, within 24 h, only when the target is a `card` with only `url`; `url` MUST equal the target's; it fills the card and changes no text. Edits of an unsent target are dropped |
| `unsend` | `target`; `target_seq` (the target's conversation `seq`, which the bundle also states in the clear so the server can recount, `messages-api.md` §7); optional `previous` (`seq`, `sender` account id, `text` ≤ 500 bytes) | Only the target's sender account. **[sender]** within 2 minutes of the target's `sender_ts` (`unsendWindow`, as in iMessage); **[recipient]** within 24 h (`unsendAcceptWindow`), so an unsend from a build that still offers 24 hours lands on every phone, and the sender's and the friend's never disagree. A newer sender never sends one past 2 minutes, except for a target the server never confirmed to it (no `seq` yet: still uploading, or given up for want of an answer though it may have arrived), which it may take back within the 24 hours, and for a **mention card** whose comment its writer deleted within 2 minutes of posting it (`research/comment-mentions-design.md` §2.2 step 5: the decision is made at the Delete, so its unsend may leave later, within the 24 hours); a modified client could still unsend its own message for up to a day, which is no worse than before. `previous` is the conversation's message before the target, as the sender saw it, for rebuilding a notification row (NSE rule 9) |
| `receipt` | `state` (`delivered` or `read`), `targets` (1 to 100 client ids); optional `seq` (a group's `read` only: the conversation `seq` of the newest message read, ≥ 1); optional `can` ("What a device takes", below) | DMs, and every `delivered`: to the targets' senders only. `read` only when the sender's read-receipt switch is on. A message read as it lands in the conversation on screen gets `read` with the batch's receipts, one per sender, in place of `delivered`. A group's `read` goes once to the devices of every other member it was queued for (not the reader's own, not a blocked account's, never someone added while it waited), naming the newest messages read (up to 100, whoever wrote them) with `seq`: the reader's position, sent only when it moves. A recipient keeps each member's position: the highest `seq` their receipts sent (`member.read_seq`; of a `read` without `seq`, the highest `seq` among the recipient's own messages it names), ignoring a `seq` at or past the receipt's own, or the newest message they wrote, whichever is higher; a member's row that ends (they leave) takes its position with it. `seq` 0, or `seq` on `delivered`: `malformed`. A build before `seq` reads the receipt as any `read` and ignores the member; it names other people's messages, which it skips. The position rides on `receipt`, not a kind of its own: builds before 2026-12-09 showed a `control` with an unknown `t` as a message (fixture `body-receipt-group.json`) |
| `group_meta` | `commit` (`commit_hash` of the commit it describes, base64url); then **either** `name` ≤ 64 (the group's name; empty clears it), **or**, with no `name`, the photo: `photo` (attachment ref: a JPEG or PNG of at most 65,536 bytes) with `photo_hash` (SHA-256 of the picture's bytes, base64url), or `no_photo: true` (the group has none); a name or either of those may carry `of` (u64 ≥ 1: this body only says again what the change at that `seq` said); or `want_photo: true` (an ask for the photo; read and ignored, never sent, not kept in the history log) | `commit` MUST equal the envelope's own `membership_hash`. Else `malformed`. A body with `name` is the name and nothing else (a `photo` beside it MUST be an attachment ref and is not read); a body with neither `name`, nor `no_photo: true`, nor `want_photo: true`, nor `photo` with `photo_hash`, is `malformed`; so is `of` 0. **Any member** at the version that covers the row's `seq` may send either (before, admins only: a sender who was not an admin was `malformed`), so step 10's membership check is the whole authorization, and someone removed changes nothing after the removal. **Older builds:** a build before 2026-12-09 requires `name` and an admin: it refuses a photo body and a member's name as `malformed` (a failure record, no row, nothing shown) and keeps what it had. The photo is never a new kind: an unknown kind in class `control` shows as a message on those builds. **[app] One order for both.** The name and the photo are ordered each on its own, by the same rule. A **change** (no `of`) is ordered at its envelope's `seq`. A **repeat** (`of` set: the same word said again, to someone added, to a device that asked, before the server's copy of the photo goes) is ordered at `min(of, seq)`: where the change it repeats was, never above its own envelope. A device takes a word whose order is above the one it holds; below, it drops it. At the order it holds: for the name, the greater name stands (only a false `of` makes two); for the photo with the same `photo_hash`, only the ref is news (a device that shows the picture notes that the server holds a copy until the ref's `expires_at`, and keeps the ref it checked itself; a device that does not show it fetches under this ref, in place of one that failed or is still on its way); for the photo with another `photo_hash` (only a false `of` makes that) the greater hash stands, no photo being the least. So any two devices that get the same words end on the same name and photo, in whatever order the queue and the history log bring them. Nobody is special: any member who holds the picture may repeat it, with the order it holds. A device believes no ref's `expires_at` beyond 31 days from when it came. **What shows:** only the picture the word held names. The one before it may stay on screen while the new one is being fetched; when that fetch fails for good the device shows no photo, so devices that hold the same word show the same. A device ignores a `group_meta` for a conversation its account deleted or is no longer in, and keeps no record of it. **Lines:** a "named the group" or "changed the group photo" line shows only for a change, and only where it differs from the line before it in `seq` order (a build before 2026-12-09 says a name again without `of`: the same name adds no line). A repeat adds none. **Known limit:** `of` is a claim nobody can check. A member running changed software can send a repeat whose `of` is its own `seq`: every device takes it as the newest word, with no line. That is changing the photo or the name, which any member may do, minus the line. **No asking:** `want_photo` is read (it is not `malformed`) and ignored; no device sends it and none answers (a build of 2026-12-09 did, and it could be turned into traffic). A device that misses the picture has it with the next change, the next repeat to someone added, or the next fresh copy. **History log:** only changes are recorded (§9C); repeats and asks are not |
| `profile` | `name` ≤ 64, `avatar` (attachment ref, optional: the photo, a JPEG or PNG of at most 65,536 bytes), `no_avatar` (bool, optional: the sender has no photo) | Names and avatars are never sent to the server in the clear by this body. One exception, outside Messages: a friend who mentions you in a public Site Comment publishes the name they see for you with the comment (and `privacy.md`, Messages). **[app]** A sender's newest name wins by the envelope's server time `at` (it comes in every shared conversation, so `seq` does not compare), whatever order the queue and the history log bring them in. The photo the same way: `avatar` is a new photo (fetched, then shown in place of the one before), `no_avatar: true` removes it, and a profile with neither says nothing about it (the photo shown stays). A recipient keeps the photo it fetched; the server's copy is needed only once. A sender sends the same ref again in that conversation while the server keeps it 7 days more, and a fresh upload after |
| `resend_request` | `targets` (1 to 20 client ids) | §11 |
| `resend` | `original` (`client_id`, `sender_ts`, `membership_version`, `class` and `notify` as the wire's names, e.g. `"message"`, `"normal"`; `reply` optional: `client_id`, `sender_account`; `body_b64` = the original body bytes, base64url; `sig` = 64 bytes, base64url: the sending device's signature, as §8's, over the original's `H` for this recipient, with this envelope's `prekey_id`; without it the body is malformed) | §11. The only kind allowed above 15,000 bytes: up to 21,000, in bucket 32,768 (below) |
| `sync` | `op`: `delete_conversation` (`conversation_id`, `through_seq`: the receiving device deletes messages up to that `seq` and keeps newer ones; optional `delete_id`, a UUIDv7 naming this delete, the same as the settings record's `cleared_by` entry), `mark_unread` (`conversation_id`, `unread` bool), `prefs` (`read_receipts` bool), `can` (only the member `can`, which it MUST have); any `op` may carry `can` ("What a device takes", below) | Class `self` only. Keeps the account's own devices in step for actions with no server state |
| `typing` | `on` (bool) | Class `ephemeral` only; it has no `seq`, so membership is checked against the current receive state and a mismatch is dropped silently; dropped if `sender_ts` is more than 30 s old; never recorded against replay, so a recipient also drops one whose `sender_ts` is not above the last it took from that device in that conversation. **[app]** Sent only to the other members' devices (not the account's own), only in an accepted conversation that is not a request either way, never to or from a blocked account, never to an account whose key change waits, and only while Read Receipts is on; a recipient applies the same rules before showing it. A recipient ends "typing" 10 s after the last `on`, at a `message` envelope from that account, and when its stream ends. Every failure is dropped silently: no failure record, no resend request (decisions.md, "Messages: typing indicators") |

**Countdowns** (§13): optional members that a
build before them ignores (the text shows, the reaction is a reaction). `countdown`
`{"duration_s": n, "line": u}` on `text` and `card`: `n` an integer 60 to 14,400; `u` (optional)
the UTF-16 length of the line the sender added at the end of `text` for older builds ("\n⏱ 10
min"), which a newer build hides only when those units start with "\n⏱". Anything else, or a
start while another sender's countdown in that chat still runs (one running per chat), makes only the countdown void; a start while the same sender's own runs replaces it. No hourly or daily count makes a countdown void (builds
b68 to b75 still void a sender's fifth in an hour in one chat).
The end is the row's `at` + `n` seconds. `countdown_change` on a `text` that replies to the
countdown (its reply header names the target and its sender), with no `mentions`:
`{"target": client id, "add_s": 300}` or `{"target": client id, "cancel": true}`, valid only from
the countdown's sender, with a `seq` above the countdown's and an `at` below the end held at that
point, at most three `add_s`. `answer` on a `reaction` with its own emoji (`in` 👍, `late` ⏳, `out`
👎), not a removal; a person's answer is their newest such reaction by `seq` while it runs, and a
plain reaction clears it; at the end the answers freeze. Every phone folds the same events
(`CountdownTimeline`), so arrival order never changes the result.

**Mention ranges**:
`mention_ranges`, optional on `text`, `card`, `media` and `file` (beside their `text`) and on an
`edit` of mode `text`, is a list of at most 32 objects `{"a": account id, "s": start, "l": length}`,
offsets in UTF-16 code units of the body's `text` as sent. A recipient drops the whole list when
it is not a list, holds more than 32 entries, or `text` is not already clean (compared scalar by
scalar with its sanitized form); then each entry alone when `a` is not a lowercase id, `s` or `l`
not an integer, `l` 0 or over 256, the range passes the text, either end is not a grapheme
boundary, its words hold a line break or nothing visible, or it overlaps an `https://` address;
then sorts by `s`, `l`, place, and drops each overlapping one already kept; then, for display,
those naming a non-member at the envelope's version or the sender. A failure never makes the body
`malformed` (the §9 JSON rules still apply to the whole body). An `edit` without the member means
the new text has none. Builds before it ignore the member and show the text, which always holds
the words.

**Attachment ref:** `id` (server attachment id), `key` (32 bytes, base64url), `sha256` (of the
whole encrypted object, base64url), `size` (encrypted bytes), `type` (`image/heic`,
`image/jpeg`, `image/png`, `video/mp4`), `w`, `h`, `duration_ms` (required for `video/mp4`, optional otherwise), `expires_at` (ms, the
server's deletion time from finalize, `messages-api.md` §9), `thumb` (optional, ≤ 2,048 bytes
JPEG, base64, for the bubble's first frame; where an album's do not fit its 15,000 bytes together,
the sender makes them smaller or leaves them out, never an item). Several messages of the same conversation may carry the same ref (a resend); a ref is
never reused in another conversation, whose members could not download it (`messages-api.md`
§3).

**A photo that comes later.** A message may come before its photo's object. Such a photo's ref in
`media` has `later: true`: its `id` is that of an upload that may not be finished, or may never be, and its
`expires_at` is provisional and ends nothing. `later` is a bool, or the body is `malformed`; it is
read only in `media`, and ignored on a `video/mp4`. Once the object is up, the sending device sends
an `edit` with `mode` `object`:

| Member | |
|---|---|
| `target` | the message's client id |
| `index` | the photo's place in `items`, 0 to 9 |
| `sha256` | the object's hash, as in the ref: the same sealed bytes |
| `id`, `expires_at` | the object as the server holds it, perhaps not the first `id` |
| `n` | 1 to 1,000, higher in each such edit of one photo |

**[recipient]** It counts only from the **device** that sent the target, for a photo whose ref had
`later`, with the same `sha256`, with an `n` above the last one applied, and while the photo is not
here; anything else changes nothing. Its `seq` and its age do not matter. It is no edit to a person: no word changes, nothing is marked edited, no notification, no
unread mark, no receipt. One that comes before its message waits for it. Until an edit comes the
recipient shows the photo's stand-in and does not take the object for lost, whatever the server says
of the first `id`; it may ask for that `id` now and then, since the edit itself can be lost. A build
before `later` reads the ref as any photo's and drops the edit as `malformed`.

**What a device takes.** `can` is a list of at most 16 names, each at most 32 scalars, of what the
sending device can take; else the body is `malformed`. An unknown name is ignored. The one name today is `later`: this device waits for a photo whose ref
has it. A device puts `can` into every `receipt` and `sync` it sends, and sends its account's other
devices a `sync` with `op` `can` once a week and when one is new. **[app]** A recipient learns it
from the live queue only, never from the history log or from an envelope that was held or parked, and
only of a device in its account's list. It
holds for 14 days from the word's `sender_ts` (never later than the recipient's clock). A `receipt`
or `sync` of that device without the name ends it at once, whatever its `sender_ts`; one from the
log or from a hold does so when it is newer than the word it ends. After that only a newer one brings
it back. It ends with the device's place in its account's list.

**File ref**: `id`, `key`, `sha256`, `size` and `expires_at` as an attachment ref;
`type`, a MIME type as RFC 6838 restricted names, lowercase, `type/subtype`, 3 to 127 bytes; `name`,
1 to 255 scalars after the text rules, with no `/`, `\`, `:` or line break, no leading `.` and no
leading or trailing space. Else `malformed`. **[app]** The type is only a hint for the icon and
the viewer: a received file is stored under an extension chosen from its type (never from its
name), and anything a viewer would run as a page (HTML, XML, SVG, scripts) is stored as plain text.
It is encrypted, framed and checked exactly as an attachment. The server reserves it in the
`video` size class (100 MiB, `messages-api.md` §9), so it never learns that an object is a file.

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

## 9A. The account's own profile

The name and photo a person sets belong to the account, not the device. The server keeps one opaque blob
per account (`messages-api.md` §4A) that only a holder of the account key can open. Friends
still learn the name only from `profile` bodies (§9); the blob is for the account's own devices.

**Key [app].** `profile_key` = HKDF-SHA256 (RFC 5869; CryptoKit's `HKDF<SHA256>`) with input key
material the account key's 32-byte private seed (§4), salt = `account_id` (16 raw bytes), info =
`label("plain.profilekey.v1")`, 32 bytes out. `key_id` = `SHA-256(label("plain.profilekeyid.v1")
|| account_key)[0:16]` over the account's public key, which the server already holds. The account
key signs device lists and nothing else (§4); HKDF under its own label keeps this derived key
apart from every signature.

**Plaintext [app].**

```
u8   1                    format
u32  n, then n bytes      UTF-8 JSON: {"name": 0 to 64 scalars, "updated_at": ms}
u32  m, then m bytes      the photo, JPEG (m = 0: no photo)
zero bytes                up to the next multiple of 1,024
```

The JSON follows §9's strict rules (I-JSON, NFC, controls stripped); unknown members are ignored.
The padding hides the name's length; the photo's size shows to the nearest KiB.

**Blob [app, server].**

```
u8   1                    version
key_id                    16 bytes
nonce                     12 bytes, random (CryptoKit's ChaChaPoly)
ciphertext || tag         ChaChaPoly under profile_key; tag 16 bytes
aad = label("plain.profile.v1") || account_id || key_id || u8 version
```

At most 163,840 bytes, at least 45 **[server, app]**. A fresh random nonce per seal; a key seals a
handful of profiles in its life, far below ChaChaPoly's random-nonce bound.

**Reading [app].** A blob opens only under this device's account key, the one that matches the
account's current device list (§5, §6):

1. Version other than 1: written by a newer Plain. Left alone: never overwritten, never asked
   about.
2. `key_id` not this key's: sealed under a key the account replaced (§6; a phone without iCloud
   Keychain made a new one). It is no profile for this device.
3. A blob that fails to open, a format other than 1, a length that runs past the end, non-zero
   padding, or JSON that breaks §9's rules: no profile (logged).

**Writing [app].** Revisions are the server's (api §4A): a write names the revision it read
(`base`), and the server takes it only if that is still the current one. Last writer wins: the
person's own save rewrites on top of a newer revision; a background write (a name kept from
before this rule) never does.

- The account becoming ready on a device (enrollment, §5) reads the profile before the account
  shows as ready, so the name and photo are there before anything asks for them. An unreadable
  answer (offline, an older server) changes nothing and is tried again at the next start.
- Readable: it is the profile, unless this device holds a save made on top of that same
  revision, which is then written.
- None, or none this device can read (rules 2 and 3): a name or photo this device holds (one
  set during sign-up, or kept from before this rule) is written. A new account's sign-up asked
  for the name already, so the device that set its username writes its profile, empty name
  included. With nothing to write, the
  person is asked for the name once (the Passport); their answer, an empty name included,
  becomes the new blob under this device's key. Not Now asks nothing more on this device.
- A save is kept on the device until the server has it, and written again at each start.
- A name restored that differs from what conversations last heard is sent to them again (§9
  `profile`).
- **Every device stays current**: each connect reads the profile again
  (at most every 30 s), the server's `profile` stream event reads it at once (api §4A), and so
  does a `profile` body from another device of the account that names another name (a server
  without the event). A rename on one phone therefore reaches the others, which then send the
  new name, never the old one.

**Accepted limits.** The server can withhold the blob or serve an older one of the same account
(rollback): the name is not a secret from the person's own devices, and friends get theirs from
`profile` bodies. A replaced account key (§6) loses the old blob by design: there is no
forward link from the old key (§6 rule 5), so the person types the name once.

## 9B. The account's settings

What a person chooses belongs to the account (docs/messages-account-data.md §3). One sealed record per account (`messages-api.md` §4B), read and written by revision like §9A.

**Keys [app].** Every account-data key is HKDF-SHA256 over the account key's private seed, salt =
`account_id`, info = its own label, 32 bytes: `settings_key` (`plain.settingskey.v1`),
`history_key` (`plain.historykey.v1`), `history_id_key` (`plain.historyidkey.v1`). `key_id` =
`SHA-256(label("plain.accountdatakeyid.v1") || account_key)[0:16]`.

**Blob [app, server].** `u8 1 || key_id || nonce(12) || ChaChaPoly(plaintext) || tag`, aad =
`label("plain.settings.v1") || account_id || key_id || u8 1`. Plaintext: `u8 1`, `u32 n`, `n` bytes
of JSON, zero padding to a multiple of 1,024. At most 65,536 bytes. A blob under another `key_id`
or that fails to open is no record (written anew); a newer version is left alone.

**JSON [app].** `read_receipts` (bool, default true), `pins` (conversation ids; a device pins at
most `FixedChoices.messagesMaxPinned`, the record keeps every pin and never cuts one), `unread_marks` (conversation ids), `cleared` (conversation id →
`through_seq`), `cleared_by` (conversation id → its latest delete's `delete_id`), `trust` (account id → `{"key": base64url account key, "verified": bool, "auto": bool}`; `auto`: taken by itself, §6 "Who waits"), `reaction_uses` (one emoji → the seconds of its newest uses, at most 8, for at most the 24 emoji used last; a writer adds its own as a union, then that cut), `gen` (the record's
own count of writes, sealed with it). Unknown members are kept and written back.

**Writing [app].** A device keeps its changes as operations (Read Receipts, pin, unpin, mark,
unmark, clear, trust) until a write takes them: read, apply the pending operations on top, write
with `base` = the revision read; `revision_conflict` reads again. `cleared` takes the larger
`through_seq`. Each write raises `gen` above every `gen` the device has applied. A device that held
Read Receipts Off before this rule writes Off when the record has no value.

**Reading [app].** Once per start, after every write, and on the stream's `settings` event. A
record with a lower `gen` than one the device applied (a server serving an old copy) is ignored;
a change of the device's is written on top of the newer record it knows. A record that fails to
open is not taken as "nothing chosen": the device keeps its state (one under another `key_id`, a
replaced key, is no record). The
record (with pending operations on top) is applied whole: pins and marks become exactly its own;
each `cleared` entry deletes up to its `seq` and marks the conversation deleted unless a newer
message exists; a `trust` entry marks a `tofu` contact whose pinned key matches as `verified`, and
accepts a pending key change (§6) whose candidate key matches. A fork on the same key (§5) is
never accepted this way. An entry for another key than the pinned one is compared with the
contact's chain (§5 "First contact"). An automatic entry (`auto`) never replaces one
whose `verified` is true. A person's choice replaces a verified entry only when that is the entry
it was made against: a pending operation carries the entry as it was then, so one that arrives
late never takes away a check another device made meanwhile.

**Read Receipts [app].** `read` receipts go out, and others' Read shows, only while the switch is On
**and** the device has read the record once. Off deletes the `read` receipts still in the outbox. In a
group, others' Read is the members' positions (who has read up to which message): Off shows none.

## 9C. The history log

Every envelope the account accepted, sealed under `history_key`, kept once per record id by the
server (`messages-api.md` §4C; docs/messages-account-data.md §4).

**Record ids [app].** An envelope: `HMAC-SHA256(history_id_key, label("plain.historyid.v1") ||
conversation_id || u64 seq || sender_account || sender_device || client_id)[0:16]`, so every own
device that accepted the same row makes the same id. A snapshot:
`HMAC-SHA256(history_id_key, label("plain.historysnap.v1") || conversation_id || author ||
client_id)[0:16]`. An unsent place: the same with `label("plain.historyunsent.v1")`, so it
never takes the snapshot id an unsend forgot. A deletion (kind 4): the same with
`label("plain.historydeleted.v1")`, one id per message whichever device deletes it.

**Plaintext [app].** `u8 1` (format), `u8 kind`, `id conversation_id`, `u64 seq`, `u64 at`, then
for kind 1 (envelope) `u32 n || H`, `u32 m || body`, `sig`; for kind 2 (snapshot) `id author`,
`id client_id`, `u32 n || JSON` (the stored message: kind, times, text, card fields, reply target,
edit count and last edit `seq`, delivered, read, reactions); for kind 3 (unsent place) `id author`, `id client_id` and nothing else: no words; for kind 4 (a message deleted for me) the same fields as kind 3, with `seq` the message's (0 if it had
none) and `at` when it was deleted (ms): no words. Zero padding to the smallest of
256, 512, …, 16,384, 32,768 that fits. A reader that does not know a kind skips the record.

**Blob [app, server].** `u8 1 || key_id || nonce(12) || ChaChaPoly(plaintext) || tag`, aad =
`label("plain.history.v1") || account_id || record_id || key_id || u8 1`. 45 to 32,829 bytes.

**Writing [app].** In the transaction that applies an accepted envelope of a recorded kind (`text`,
`card`, `media`, unknown message kinds, `reaction`, `edit`, `unsend`, `receipt`, `profile`,
`group_meta` when it is a change, `sync` but for `op` `can`; not `met`, `typing`, `resend_request`, `resend`, nor a
`group_meta` that carries `of` or `want_photo`), from the queue or released
from held, the device stores the record for upload. The original inside a `resend` (§11) is recorded
as the envelope it is, under its own id, `seq` and time, with the `H` and `sig` that were checked;
another device of the account may have recorded it with the first ones, and the record that came
first stays. Messages stored before this rule go up once as
snapshots, and so do the last 35 days of messages of a device that signs in again under a new
device id (every phone does after a server restore: operations 7.4), with the place of each
unsent one as kind 3. An unsend, a deleted conversation (by tap, `sync`, `conversation_state` or the
settings record) or a message deleted for me (by tap or a kind 4 record) sends the erased messages' record ids (envelope, snapshot and their edits) to
`forget`, before any upload; an edit of a message already unsent is never uploaded.

**Reading [app].** After every queue catch-up and on the stream's `history` event, from the
device's cursor to the head, page by page; the cursor is saved after each page. Per record: skip an
id seen before; open it (version, `key_id`, AEAD); check the id equals the one computed from the
opened fields, `recipient_account` is this account, the header's conversation is the record's,
`SHA-256(body)` = `body_hash`, `sender_ts` is the client id's time, and `sig` verifies under
the sender device's key from any list of the sender's chain; else skip it. A sender device no list
this device holds names (added while this device was away, or in a chain longer than one page) is
looked up once per pass: the sender's current list (offered to the pin like any list), then every
earlier list, page by page. Then: a key, check it; the sender's new list or key waits for the
person's Accept, park the record and try it again when that pin changes (a list arrives, Accept);
the server refuses (404: the account is gone with its keys) or no list of the chain has the device,
skip it for good and read on (a receipt from an account gone with its keys still applies: it
carries no words, and the record is the account's own); no answer, stop the pass with the cursor before the record (only an
unknown outcome waits). A record whose conversation this device does not hold yet waits and is
applied when it arrives. An envelope whose replay key exists is a duplicate. Otherwise it is
applied as an envelope from the queue, without the queue cursor, the queue's own `ingest_seq`,
receipts, read position or notification. Others' messages count as unread past the account's read
position (`GET /v1/unread` `reads`, read before the pass recounts), the same on every device. The
replay record is written, so the queue's copy later is a duplicate. A receipt or card edit whose
message is not here yet waits for it; parked effects go 213 days after they were parked. A snapshot
creates a message that is missing, with its reactions, counted like any message from the log; on
one that is here it adds only what is newer (Delivered and Read, an edit past the last applied
`seq`, a person's newer reaction); an edit at
or below its last edit `seq` is not applied again. An unsent place erases the message if it is
here, else stands as "Message unsent" at its `seq`. **Delete for me (kind 4, MS-212).** "Delete" on
one message writes, in the deleting transaction, a kind 4 record for upload and keeps the message's
name (conversation, author, client id) on the device. A kind 4 record is applied at once, whether
or not its conversation is here (no sender check: only the account's devices seal under its
history key): the message goes if it is here, its records are forgotten, and its name is kept, so
the queue, the log (envelope, snapshot, unsent place, an edit's record) and a placeholder never
bring it back; a log record of it that comes back is skipped and forgotten again. A deletion a
deleted conversation's `cleared` covers changes nothing, and a deleted conversation drops the names
its range covers (`0 < seq <= through_seq`). A device sends every name it keeps up again as kind 4
records when the log may have lost them: it finds the log behind its cursor, it signs in again
under a new device id (a restored server), or the page's `floor` rose past the one it last saw
(the trim). Older readers skip kind 4 (the unknown-kind rule above) and mark it seen; after the
upgrade a device reads the log once more from the start for kind 4 only. A placeholder this device could not open is
filled from another device's record. A log whose `head` is below the device's cursor was restored:
the device reads it again from 0 (seen ids are skipped); a device that signs in again under a new
device id does the same.

**Accepted limits.** The server can withhold records or serve an old prefix, never forge, alter or
move one (the aad binds each blob to its id). A replaced account key (§6) loses the log, as it
loses the profile.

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
§5). Commits are kept for the conversation's life. Two admins racing: the
first to take `seq` wins; the other gets 409 `membership_stale` with the commits it missed, and
its client re-validates its intent against the new state and re-signs a new commit. Commits a 409
carries are checked against each actor's current list only (§5 "Verification over time"). The server
queues each accepted commit as a `commit` row to every device of every account in `M` ∪ new list,
so a removed member learns of its removal.

### Sends against a version [sender, server]

Every envelope names `membership_version`. The server refuses a bundle whose version is not the
current one with 409 `membership_stale` and the missing commits; no row and no dedup record are
written, so the sender re-validates the commits, reseals to the new members with the **same**
`client_id`, and resends. **[app]** The commits move the send state only when every
actor device is in its account's current accepted list and no actor is `changed`. Otherwise the
device processes its queue, where each commit is judged at its own place (a device removed after
it signed passes there; a revoked key the server shows only in the 409 never does; a pending
identity change waits for its Accept), and sends again with the usual retry: it never reseals for
a member such a commit adds. A bundle and a commit on the same conversation serialize on the
conversation row, so every device sees a conversation's commits and envelopes in `seq` order.

### Recipient rules

A device keeps two membership states per conversation:

- **Receive chain**: every commit it has validated, each with its version, `commit_hash`, member
  list and the `seq` the server gave it. Version `v` **covers** the `seq` values above commit
  `v`'s `seq` and below commit `v + 1`'s (or all above, for the head). Envelopes are checked
  against the version that covers their row's `seq`, so a check never depends on when it runs. The
  **receive state** is the newest version reached by processing `commit` rows in queue order.
- **Send state**: the receive state, or a later state the device validated from commits it fetched
  (after a 409 `membership_stale`). Bundles are sealed for it. When the matching `commit` rows
  arrive, the receive state catches up; a row whose hash differs from the send state's at that
  version is `membership_fork`.

Rules:

1. **Bootstrap.** The first row for a conversation in a device's queue is always a `commit` row:
   the commit that added the account (or created the conversation), or, for a new device of a
   member, the conversation's head commit, which the server enqueues to the device when it enrolls
   (`messages-api.md` §4). On it, the device fetches the chain from version 1 through that commit
   (`GET .../commits?after=0&through=v`) and validates every commit in order against the table
   above. Each historical actor device must appear in some list of the actor's chain (§5), found
   by walking `prev_hash` back from the actor's pinned list (list history, `messages-api.md` §4);
   lists signed by an earlier key of that account count, because the chain links them. A chain that
   fails leaves the conversation unusable: "Can't verify this group.", with Leave. Then the receive
   state is that commit. **[app]** While the answer has a commit of a group that does not read, the
   row waits, acknowledged, with every later row of the conversation behind it, and is tried again
   with the next `commit` row, the next list and at each connect. So does one whose chain has
   an actor the server does not have, or does not verify while one of its actors is `changed`: the
   key that waits for the Accept may have signed it.
2. A later `commit` row is applied when `pred_version` and `pred_hash` equal the receive state (or
   after rule 4 fills a gap), its actor device passes §5's queue-relative check at the row's queue
   number, and it is valid by the table. An actor device that fails that check after a list fetch
   (unknown, removed, or of an identity change not yet accepted) is never taken from another list:
   the row waits at its place, acknowledged, with every later row of its conversation behind it,
   and is applied when the actor's list arrives or the user accepts. **[app]** A row that waits
   past 30 days makes the conversation "Can't verify this group.", except while any waiting row's
   actor is `changed`: that one waits for the user's choice however long it takes, and its 30 days
   start again at the Accept. The rows of a conversation that has not begun wait while any contact
   is `changed`. A row whose `pred_hash` differs, or a second commit at a version already applied with a
   different hash, is `membership_fork`: refused and logged; the conversation shows "Can't verify
   this group." and accepts nothing more. Recovery in v1 is leaving and making a new group. A
   `commit` row whose hash equals a commit already in the receive chain is skipped; one that
   equals a commit held only in the send state is applied as any commit row.
3. An envelope is accepted only if its `membership_version` and `membership_hash` equal the
   chain's version that covers the row's `seq`, and the sender is a member at that version. Row
   `seq` values of one conversation MUST strictly increase in queue order; a lower or repeated one
   is refused (recorded as `malformed`), except a `commit` row equal to a commit already in the receive chain, which is
   skipped (a returning device gets the head commit again at enrollment). The server orders every commit and envelope of a conversation by `seq` into each
   device's queue, so an honest server never delivers anything else; any other version is refused
   (`not_member`, or `membership_fork` for the same version with another hash). Pending and held
   envelopes are re-checked against the version that covered their own `seq`. Where a waiting
   envelope of a group names a later version than the receive state, the commits up to it are
   fetched first (rule 4) and those before the row's `seq` applied. The rows behind one waiting
   envelope share one answer a session: a final refusal, or no such commit, leaves them judged by
   the chain as it is, and commits that do not verify refuse them as `membership_fork`. A failure
   that may pass keeps the row for the next try, and a commit whose actor waits for Accept keeps it
   until then.
4. **Gaps.** When rows expired (`expired_through` passed rows the device never processed), or the
   device's account rejoins after a removal (it got no commits while removed), a `commit` row can
   arrive whose `pred_version` is above the receive state. The device then fetches the missing
   commits with their `seq` (`GET .../commits?after=<receive version>&through=<pred_version>`),
   validates them in order, adds them to the chain, and applies the row. Unlike bootstrap, each
   actor device must be in its account's **current** accepted list: the
   chain is one this device already holds, and a commit with no place in the queue cannot show it
   was signed before its device was removed. A removed (revoked) device's commit makes the
   conversation "Can't verify this group."; an actor that is `changed` makes the row (or the
   envelope that needs the commits) wait for the Accept. Accepted limit: a phone offline past the
   life of its queue's rows whose gap holds a commit from a device removed since then shows "Can't verify
   this group." for that group. The same recovery runs when an **envelope** names a version above
   the receive state (its commit rows expired and none followed, as in a DM): the device fetches
   and validates commits through that version, with their `seq`, before checking the envelope. This is not a fork: a fork is only a commit whose `pred_hash`
   disagrees with a commit the device already holds at that version. Messages from the gap stay
   missing; a rejoined member never gets what was sent while it was out.
5. Removal stops routing at once on the server. A removed member's devices keep their history and
   show "You were removed."
6. Rejoining is a new `add`. A new member, or a new device of a member, gets only envelopes sealed
   to it after the sender knew of it; it never sees earlier messages (the chain gives it the member
   history, not the messages).
7. When the group has a name, the admin who adds or creates sends the current `group_meta` in
   the same request or right after, at the new version, to every member device (`messages-api.md`
   §5); said again to someone added or to a member's new device, it carries `of` (§9). Renaming
   is a `group_meta` with `name` from any member at any time. The
   photo is a second `group_meta`, without `name` (§9): from any member at any time. It is said
   again (`of`), so that people added later and new devices have it: by the device that added a
   member and by whoever changed the photo last, once the add comes back in their queue (every
   change before the add is applied by then); to the account's own new device, by its other
   devices; and to everyone when a device
   uploads a fresh copy, which each device does on a day of its own between the 16th and the 23rd
   after the last upload it heard of, so that normally one device does. The photo never depends
   on the server's 30 days while one device that holds it is around. A photo at creation is not
   offered yet.
8. A malicious server can show different members different chains only by forking at some
   version; each side then refuses the other's commits and envelopes, so a fork stops the
   conversation instead of adding a reader.
9. **A server that is behind** (a database restore, operations 7.7) holds an older chain than the
   members, or no conversation at all. Nothing brings a group's chain forward in v1, and no
   device ever goes back to an earlier version (that would let a server return a removed member).
   - **Group.** A send or commit answered 409 `membership_stale` with a head below the device's
     own version, or 404 `not_found` for a conversation the device holds, marks the conversation
     "Can't verify this group." It accepts and sends nothing more; the history stays. Recovery is
     a new group (accepted limit; a group unchanged since the restore point is not affected).
   - **DM.** A DM has one commit and its member list can never vary, so its create commit may be
     replaced. On 404 `not_found` the device signs a new create commit and resends. A device that
     holds a DM and gets a valid create commit for it with another hash (a `commit` row, or 409
     `exists`) adopts it from that row's `seq` on: envelopes are checked against the create
     commit with the highest `seq` below their own. This is never `membership_fork`.

### Deleted accounts

The server cannot sign commits. When an account is deleted, the server sends an `account_deleted`
row to every device that shared a conversation with it and stops sealing targets for it (it is
never required and has no prekeys); senders stop sealing to it. Its list chain stays readable
through list history while any commit it signed exists, so bootstrap still validates its commits. It stays in member lists, with its role, until an admin removes it. Accepted limit:
a group whose every admin deleted their account keeps working for sending and leaving (a leave by
a member keeps the deleted admins listed, so the leave rule holds), but nobody can add, remove,
promote or rename.

A device that never pinned the deleted account (a new device bootstrapping an old group) fetches
its retained head list and history (`messages-api.md` §4) and pins it for checking history only:
nothing is ever sealed to it.

A device that processes `account_deleted` shows the account as "Deleted account", stops sealing
to it and keeps its messages. The row is the server's word, not a signed message, so it must not
be able to erase history; what the person wanted gone they unsend first.

## 10A. Accept proofs

Who accepted a DM request is no longer the server's word. The account that asked (the requester:
the actor of the DM's create commit) acts on an accept only with proof that a device of the other
member (the acceptor) made it. Three things are proof:

1. **An accept statement** `AP` that checks (below).
2. **A message of theirs.** An envelope of class `message` from the acceptor's account in this
   DM, accepted under §8 (every step, so signed by a device in the list this phone accepted and
   bound by `membership_hash` to this DM's create commit), from the queue or from the history log
   (§9C). Writing in the DM is accepting (`messages-api.md` §8), and the envelope is the device's
   signed word for it. A message of theirs this phone already stores counts the same; a
   placeholder for a message that could not be opened never does (its sender is the server's word).
3. **Their create commit.** In a DM the other account created, nobody waits: the commit is that
   account's signed word.

### The accept statement

The device on which the person taps Accept signs `AP`, with its device key:

```
label("plain.accept.v1")
id    conversation_id        the DM
hash  request_hash           commit_hash (§10) of the DM's create commit: the request it answers
id    requester_account      that commit's actor_account: who asked
id    acceptor_account
id    acceptor_device
u64   issued_at
```

`AP` is 120 bytes; the wire carries `AP` and `sig` (64 bytes) as `{"ap", "sig"}`
(`messages-api.md` §8). It is not sealed: it says only what the server already knows (who accepted
whom, where).

**Making one [acceptor].** Only on a device that holds the person's own act, never from a row
that says another device accepted (that row is the server's word): with `POST …/accept`, at
Accept, at the accept a reply with a photo or file makes before its upload, and by itself on the
group record below. Only in a DM whose create commit the other account signed. A fresh one is
signed for each try.

- **At Accept.** The conversation carries a mark, a number the device makes for that one Accept,
  while the request is on its way. Deleting the request, a newer request in its place or a block
  of its sender removes the mark. When the server's answer comes, the Accept is finished on the
  device (the request becomes a conversation, its sender a friend) only while that same mark
  still stands, in one write. The mark is set, in one write just before the statement goes,
  only for a DM still shown whose other member is not blocked; a delete stores itself (mark
  gone, never evidence) before it is sent. Any failure, a lost answer too, removes the mark: the person sees
  the Accept fail and taps again. Nothing finishes an Accept later: a connect never turns a
  request into a conversation.
- **Owed.** An Accept that finished on the device while the server did not say it holds the
  statement (a server from before proofs answers 204) keeps its mark, and each connect sends a
  fresh statement until the server holds it or refuses it. Only the statement goes: nothing on
  the device changes. Just before it goes, the device reads again that the mark stands, the DM
  is a conversation, its other member is not blocked, and the Accept finished here (or the
  group record below still holds).
- A reply needs none: the message is the proof, and it cannot arrive without itself.

**Accepted before, in a group [acceptor].** The server shows no request for a
DM whose creator this account accepted before (api §8), so nobody taps anything there. The device
signs the statement by itself on one kind of evidence, all of it stored on the device:

- a group, shown as a conversation, for which **Accept was tapped on this device**, that the
  DM's other member added this account to;
- no mark that the person ever **left, declined or deleted** that group on this device. The mark
  is written the moment they do it, before anything is sent, and is never cleared: not by the
  server's answer, not by being added again, not by a later Accept;
- the DM itself is shown as a conversation, was never deleted or declined on this device (the
  same mark), and its other member is not blocked.

It is read in the write that marks the statement owed, and again just before each statement
goes, so a leave or a block in between stops it. It is looked at once, when the DM first reaches
the device as a conversation (a DM that reaches it as a request has its Accept). A
group the person made or only wrote in, a group this device does not hold, an Accept tapped on
another device, or a state only the server reports sign nothing. Nothing is derived from the
group's commits, echoed or not. Without the record the DM gets no statement from this device,
and the one who asked waits for the person's own word: a message in the DM, or Accept where a
request is shown.

**Checking one [requester, server].** All must hold, else the statement counts for nothing:

1. The bytes parse exactly (no trailing byte) and `sig` is 64 bytes.
2. `conversation_id` is this DM, and `request_hash` is the hash of the create commit this device
   holds for it.
3. `requester_account` is the checker's own account (the server: the other member) and is that
   commit's actor. `acceptor_account` is the DM's other member.
4. `acceptor_device` is a device of `acceptor_account` in a list of the chain this device accepted
   (§5), and `sig` verifies under its key. A list of a pending identity change never counts, and
   nothing counts from a pin held for review (§6). An unknown device: fetch the current list
   once, then the account's earlier lists (`GET …/devices/history`, kept only where they link to
   the accepted chain), and try again. **[server]** the device is the session's own, in the
   current list.
5. `issued_at` is not before the create commit's `issued_at` minus 10 minutes, and not more than
   10 minutes ahead of the checker's clock (**[server]** within 10 minutes either way).
6. **[requester]** The acceptor's account is not one this phone knows to be deleted.

### What the requester's phone does with proof [app]

- Proof ends the wait, marks the friend and sends this account's name and photo, **once**: when
  the wait ends. Proof that comes again, or for a DM that no longer waits, is only kept
  (`accept_proven`). Nothing is sent to an account this phone has blocked.
- A statement that is present and does not check is never an accept, at any date, and neither is
  the bare state or row it came with.
- No proof: the server's bare word (a `request_accepted` row without a statement, `accepted` in
  `GET /v1/conversations/{id}`, a send the server takes after refusing it) counts only before the
  cut-over, `messagesAcceptProofRequiredFrom` (2027-03-15), because builds from before 2026-12-08
  sign nothing.
- **Whether a DM waits is worked out, never stored.** A DM waits when the server said its
  request is pending, or, past the cut-over, when the phone holds no proof for it: no statement
  kept (`accept_proven`), no message of the other member, and not made by them. Nothing is
  rewritten when the date comes, so there is no step to miss, to race or to repeat: the lists,
  the friend mark, typing, the connect's recheck (which asks the server for each such DM's
  statement) and the queue all read the same condition at the moment they need it. An accept
  taken on the server's word before the date therefore waits again after it, whatever state the
  DM has here.
- **One gate for this account's name and photo.** Every outbox item is posted from one place,
  and just before each post, of a stored bundle too, one check runs: a `profile` for a DM that
  waits is not posted. It stays in the queue as held and goes when the wait ends. So it does not
  matter how or when it was queued, sealed, held, failed or revived, or whether the date came in
  between. The one exception is a `profile` that goes with a message the person writes (§9): a
  request shows who wrote. Past the date the same check holds a photo or
  file message in a DM without proof: its bundle carries the keys of what was uploaded, so
  whatever an upload did before the date, nothing can be opened. Uploads not yet started are
  held too, before any is picked. Both go at the proof. A send
  the server takes ends no wait then.
- **The cut-over is one-way.** A phone that finds its clock past the date keeps a mark in a
  file beside the store, which Sign Out leaves: a later clock, or another account on the phone,
  never brings the server's bare word back. Nothing else happens at the date.
- **Legacy.** A friend who accepted on a build from before proofs and has written since is proved
  by that message, on this phone and on any phone that reads the history log. One who accepted by
  Accept on such a build and never wrote shows as waiting from the cut-over until they write: no
  evidence of their accept exists, and none is made up from the server's state. The same holds
  for someone accepted only in a group whose Accept this build did not record (tapped on an older
  build or on another phone): their DM gets no statement until they write.

### What it proves, and what it does not

A device key that the requester's phone already trusts for the acceptor signed "I accept this
request" (or a message in the DM). The server cannot make one, cannot move one to another
conversation (the DM id and the create commit's hash are signed; a DM's id is fixed by its two
accounts) and cannot turn it around (requester and acceptor are named; a message's sender and
recipient are signed).

Limits, none claimed closed:

- **The device list** (§5, §6). For a friend nobody verified, the first list a phone sees is what
  the server gave it. A server that swapped the acceptor's keys from the start can sign with them;
  it could already read everything the requester sends that person, so a forged accept reaches
  nobody new. A verified friend's list is pinned to the checked key.
- **Past devices.** A statement checks against any list of the accepted chain, so that a friend
  who has since changed phones still counts on a restored phone. It proves the device was enrolled
  once, not that it still was when it signed, nor that its owner agreed: a removed (lost, stolen)
  device can sign one for a DM its account never answered, with the server's help, and can
  backdate it. What the requester's phone then sends goes to the devices in the list it currently
  accepts, which a server can also keep old by withholding a removal (§5).
- **An older request of the same two accounts.** The statement is bound to the create commit the
  phone holds. A phone with no earlier state (new, restored) takes the create commit the server
  serves; after a server restore re-created a DM (§10 rule 9), a server can serve the older create
  commit with its real statement. The acceptor did accept that request from the same account.
- **Deletion and blocks** are the server's to tell. A deleted account the phone has not heard of
  still counts. A decline (a deleted request) and a block make no statement and tell the
  requester nothing, as before.
- **A phone that never passed the date.** The mark lives on the phone. A new install whose clock
  is set before the date takes bare accepts as an old phone did; nothing signed tells a phone
  the true time.
- **The window before the cut-over.** Until the date, a server can drop the statement and show the
  bare state, and a new build takes it as an old build's accept. No signed place exists to
  announce "this account signs accepts" that old builds would not refuse (device lists and prekeys
  are parsed to the byte).
- **Once proved, proved.** The proof is kept for the DM, and the statement names the create
  commit, not one request. A friend who later deletes the chat and is asked again is a new
  request only by the server's word; so is the end of that wait.
- **A group left on another phone.** The no-tap statement rests on this device's record of its
  own Accept and its own leave. A leave made on another phone reaches it only through the
  server; until then this device still holds its record. The person did accept that account
  here.
- **A statement already on its way.** The record is read just before the statement is posted. A
  leave, delete or block in the instant after cannot call it back, as an Accept tapped a moment
  before a delete cannot.
- **What is not gated.** A request's later messages are held by the server's refusal
  (`request_pending`), for the person asked; the phone offers them again at each connect, since a
  deleted request must be able to start anew. A name already queued for a friend when the person
  blocks them is still posted, as every queued item is (the server drops it).

## 11. Replay, time and failures

### Replay records [recipient]

Kept per device: `(sender_account, sender_device, client_id)` for 213 days, in the same transaction
as the message, even if the message is later deleted or unsent. It is the one idempotency key: an
envelope whose record exists is `duplicate` and changes nothing, whoever sent it. A device writes
no record when it sends. It writes one when it commits an envelope from its queue (step 11), and
when a client id of its own account stops naming a message on it (the message is deleted, or a
Retry gives it a new id; storage R4 is the complete rule), so a late copy cannot bring the
message back. 213 days = 30 days the server
accepts an old client id (`messages-api.md` §5) + 182 days a row may wait in the queue with long
keeping + 1 day of margin. A device without it takes nothing older than 61 days (30 + 30 + 1) and
keeps its records as long as any other.

The server keeps its own dedup key `(sender_account, sender_device, client_id)` for 37 days
(30 days of accepted age + 7 of margin). **[server]**

### Timestamps

| Check | Who | Window |
|---|---|---|
| `client_id` time vs server time at submit | server | not more than 10 min ahead, not more than 30 days behind (410 `expired`) |
| `sender_ts` vs recipient clock | recipient | not more than 10 min ahead, not more than 61 days behind (213 with long keeping) when the row comes |
| Device list, prekey and commit `issued_at` / windows | server | ± 10 min |
| `typing` | recipient | not more than 30 s old |

### What each failure does [app]

Acknowledgement (`messages-api.md` §6) is cumulative, so no failure may block the queue.

| Result | Stored | Acked | Shown |
|---|---|---|---|
| `undecryptable` | Failure record (sender, client id, time) | yes | "Waiting for this message." A `resend_request` goes to the sender's devices (below). Neither happens when the row's `seq` is at or below the conversation's deletion cutoff, a failure record for that conversation, sender and client id already exists, the row's claimed sender account and client id already have a message or a replay record (under any sender device), the client id's time is outside step 7's window, or the claimed sender is this device (storage S6.5): then only the failure record is kept |
| `malformed`, `forged`, `stale`, `not_member`, `membership_fork` | Failure record only (no content) | yes | nothing, logged locally |
| `duplicate` | nothing | yes | nothing |
| `not_member` of a conversation that is not here | The decrypted envelope, marked as waiting for it, within the limits of storage S6.1; waiting messages of friends have a room of their own | yes | nothing until its first `commit` row |
| `unverified` | The decrypted envelope, marked pending; no age limit, and the room of storage S6.1, past which its header and signature alone wait | yes | nothing until verified |
| `held` | The same, marked held | yes | after Accept (§6) |

A row that does not read, or that the store refuses for good, follows `messages-api.md` §6 "Rows
that fail": a message ends as `undecryptable`.

Pending and held envelopes are re-checked from step 5 of "Opening", at their own queue number and
`seq` (§10 rule 3), when the list arrives or their conversation begins, and end in this table as
their row would have;
the replay record is written when they are finally committed. One that is dropped writes none: it
was never authenticated, and its row is acknowledged, so it cannot come again.

**A device's own `self` copy** (its `sender_device` is this device) is an ordinary envelope. The
device wrote no record when it sent, so the copy passes step 8 the first time, goes through steps
9 to 11 like any envelope, and is applied by storage S6.18: a message's copy fills delivery fields
(`seq`, server time), and an edit's or reaction's copy is where that effect is applied, in `seq`
order with everyone else's. Step 11 writes its record with the effect, so a second delivery
(`seq` and `q` are not signed, and a server could replay the copy under new ones) is `duplicate`.
No rule looks at what the device still holds as pending.

### Resend requests

1. A device that recorded `undecryptable` sends `resend_request` (class `control`) with the client
   ids to the one device that sealed them (no other holds what rule 2 needs), at most once per id
   per 24 h and 3 times in all, and stops after 7 days. The 7 days count from the failure and from
   the client id's own time: an envelope that waited here longer (for an Accept, a list) and then
   did not open is not asked for. Never from an account that is blocked, waits for an Accept or
   can't be verified, nor from a device or member that is gone. At most 100 ids of one device are
   open at a time (asked for in the last 24 h and still missing). It shows nothing and counts as nothing unsent.
2. Every sending device keeps, for each envelope bundle it sent in the last 7 days, the set of
   device ids it sealed to (the audience). It answers a request only if: the requesting device is
   in that audience; the requester's account is not now in `changed`; the requesting device is in
   its account's current accepted list; the message is not unsent or deleted by its sender; and it
   has answered that id for that device fewer than 3 times. So a device added later, or an account
   excluded at send time, never gets earlier content through a resend request; only the sender's
   own Accept sends an excluded account its copies (§6 rule 2). The request gives the id
   and nothing else: everything in the answer is the sender's own record. A message edited since
   goes with its words of now, as a copy for someone left out does. At most 100 answers to one
   device and 500 to all in 24 h, one at a time and only when nothing else waits to be sent.
3. The answer is a `resend` envelope (class `control`, `notify` `none`, new client id, the
   **current** membership version) to the requesting device only, carrying the original's client
   id, time, version, class, `notify`, reply target and body, and the original's header signed again
   for that device (§9 `sig`): the first signature went with the envelope that did not open. The
   recipient accepts it only for a client id it holds an `undecryptable` record for that still has
   its placeholder message, with no replay record for the original, from the same sender device, in
   the same conversation, and only for class `message` (no other leaves a placeholder). It builds
   the original's `H` itself: conversation, both accounts, both devices and `prekey_id` are those of
   the answer's own checked header, `membership_hash` is that of its own chain at the placeholder's
   `seq`, `body_len` and `body_hash` are those of the body it got; the client id names the
   placeholder; only time, version, `notify` and reply target come from the answer. `sig` MUST
   verify over that `H` with the device's key in the accepted list, the version MUST be the one at
   that `seq` with the sender a member (§10), and §9's checks on the inner body MUST pass. Anything
   else is passed over whole, and the placeholder stays. It stores the message under the
   **original** client id, time and `seq` without any notification (a reaction is applied as that
   effect at that `seq`, and the placeholder goes; storage S6.5) and writes the original's replay
   record in the same transaction. An edit that came while the message was missing waits for it.

## 12. Reports

A report sends, for each reported message, the decrypted `H`, body and `sig` as received
(`messages-api.md` §12; policy in `docs/messages-moderation.md`). Before showing any item, the
moderator's tool MUST check: `H` parses (§8); `body_len` = the body's length and `SHA-256(body)` =
`body_hash`; the body parses (§9); `sig` verifies over `label("plain.envelope.v1") || H` with
`sender_device`'s key from a list of `sender_account` that verifies with that account's key, from
the server's list history (`messages-api.md` §4; kept 90 days after an account is deleted,
`messages-operations.md`); `recipient_account` is the reporter; `conversation_id` is the reported
conversation; `class` is the one §8's matrix gives the body's kind (`message` for `text`, `card`, `media`, `file` and `reaction`; `control` for `edit`, `group_meta` and `team_a`). A
`team_a` item verifies only from the Plain Team account, and never as the account's AI choice (kind
`consent`). A `group_meta`
item is a change only (no `of`, no `want_photo`), and its `commit` MUST equal the item's own
`membership_hash`. An item that fails is shown as "Could not be verified" and never as text. A report of an
edited message carries the original envelope and each `edit` envelope applied to it, each an item
checked the same way, so the words shown at the time of the report are proven too. A report
cannot add or change words without failing these checks. It can omit messages: the up to 20
messages around each reported one are context, not proof that nothing is missing.

**What the app showed as Plain Team's answer** (`team_shown`). Some of the
help chat's answers never were an envelope: the app writes them on the phone. An item for one has the
body `{"t":"team_shown","v":1,"text":…,"ai":…}`, exactly these members, `text` within `team_a`'s
bounds (1 to 1,000 scalar values). Its `H` has the reporter as `sender_account` and
`recipient_account`, the reporting device as `sender_device`, class `control`, `notify` `none`, a
zero membership version, membership hash and prekey, no reply target, `sender_ts` the time it was shown, and a client
id of that time. `sig` is the reporting device's, over `label("plain.shown.v1") || H`: never the
label of an envelope, so neither can pass as the other. The kind is never sent as a message and no
app accepts it as one. The tool MUST check all of this, that the conversation is the reporter's DM
with the Plain Team account, and that the report names that account alone; it shows the text as not
proven, and never as a verified item. The app uses it only for an answer with no envelope kept, or
whose envelope holds other words than were shown.

**Manifest.** The reporter's device signs, with its device key, these bytes (moderation spec §5.1
names the fields and limits):

```
label("plain.report.v1")
id    report_id              UUIDv7
id    reporter_account
id    reporter_device
id    conversation_id
u8    category               moderation spec section 3 numbering
hash  note_hash              SHA-256 of the normalized note's UTF-8 (of the empty string if none)
u8    r ; r x id reported_accounts     sorted, unique, 1..5
u8    n ; n x { u8 role ; hash item_hash }   role 1 chosen, 2 context; in the order sent, 1..50
u64   created_at
```

`item_hash` = `SHA-256(label("plain.reportitem.v1") || u32 len(H) || H || u32 len(body) || body
|| sig)`. Items need no opening secret: the signature covers the plaintext (§8).

**A profile.** A report of a person as People Nearby showed them carries
`profile` = `{handle, name}` and signs `label("plain.report.v2")`: the same fields, with `n` from
0, then `hash profile_hash` right before `created_at`, where `profile_hash` =
`SHA-256(label("plain.reportprofile.v1") || u32 len(handle) || handle || u32 len(name) || name)`
(UTF-8). `r` is then exactly 1, and `conversation_id` is the conversation with that person, or the
nil id when there is none. The profile is the reporter's word, not a signed envelope: nothing about
it verifies but the handle, which the server compares with the account's own.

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

File `Messages/trust.snapshot` in the App Group container (storage §3, S6.19), written by the app
after every change to anything below (coalesced to at most once a second): 32 bytes of MAC, then
UTF-8 JSON:

| Member | Holds |
|---|---|
| `v` | 1 |
| `generation` | `u64`, higher on every write (storage's `trust_state.generation`) |
| `generated_at` | ms |
| `account_id`, `device_id`, `self_handle` | This device's identity and the account's current handle |
| `self_name` (optional) | The account's current shown name, for the `ping` rule of mention ranges (§8); absent in an older file: only `@handle` and the bare handle then name the reader |
| `contacts[]` | `account_id`, `handle`, `name`, `avatar` (file name, optional), `key_state` (`tofu`, `verified`, `changed`), `account_key`, `list` (`DL` and `sig`, base64), `list_version`, `removed[]` (device ids), `blocked` |
| `conversations[]` | `id`, `kind`, `name`, `avatar`, `membership_version`, `membership_hash`, `members[]` (account id, role), `state` (`accepted`, `request`), `muted_until` |
| `self_list` | This account's accepted list |

- Encoding: the rules of §9 (I-JSON, lowercase UUID ids, base64url binary, integer times in ms,
  required members as listed, unknown members ignored). `list` and `self_list` are `{"dl",
  "sig"}`; `kind` is `dm` or `group`; a member is `{"account_id", "role"}` with `role` `member`
  or `admin`; `avatar`, a conversation's `name` and `muted_until` are optional. A reader that finds a required member
  missing or of the wrong type treats the whole file as unreadable.
- MAC = `HMAC-SHA256(snapshot key, label("plain.snapshot.v1") || json bytes)`.
- Published by durable rename (storage S3.7). File protection
  `completeUntilFirstUserAuthentication`. At most 1 MiB; past that, the oldest inactive
  conversations are left out, which an extension treats as unknown. Avatars are separate files in
  `Messages/avatars/` named by the SHA-256 of their bytes, each ≤ 64 KiB, and a reader checks the
  name against the bytes.
- Deleted, with the snapshot key, on Sign Out and Delete Account.

### Generations and invalidation

- The snapshot has `generation`, a `u64` that grows with every write. After each write
  the app posts the Darwin notification `<bundle-prefix>.messages.trust`. **[app]**
- An extension reads the snapshot when it starts, re-reads it on that notification, and re-reads
  it immediately before sealing and again before sending; if the generation changed in between, it
  re-runs its checks on the new one. **[ext]**
- Sign Out and Delete Account follow storage S11.6: the App Group `session` file says signed out
  first, then the snapshot goes with the device keys, then the server ends the session. An
  extension checks the `session` file before it seals and before it sends, and without device
  keys it can open or seal nothing. Blocks and revocations are also enforced by the server (no
  rows, 401), so a stale snapshot can at worst delay a refusal, never deliver past one.
- The NSE has no freshness limit for what it displays: it can only lower what the server chose. Its
  receipt follows the rules for sealing above.

### Fail-closed rules [ext]

| Condition | NSE | Share extension |
|---|---|---|
| File missing, MAC wrong, `v` unknown, parse error, or `account_id`/`device_id` differ from the Keychain's | Passive "New message", no sound | Does not send; keeps the handoff record for the app ("Queued") |
| Any step of "Opening in the NSE" (§8) fails | Passive "New message" | — |
| Recipient contact missing, `key_state` not `tofu`/`verified`, or `blocked` | — | Does not send; handoff record for the app |
| Fetched device list fails any rule of §5 "A newer list" against the snapshot's pin and list (another key, lower version, same version with other bytes, a removed device, changed keys of kept devices) | — | Does not send; handoff record for the app |
| Fetched list passes and is newer | — | Uses it for this send only; writes nothing |
| Server answers `membership_stale`, `devices_changed` or `prekey_stale` that it cannot satisfy by the rows above | — | Does not send; handoff record for the app |

### The notification extension's receipt

For a message that passed every step of §8 "Opening in the NSE", the NSE seals one `delivered`
receipt (§9) to the sender's devices and posts it to `POST /v1/bundles`, so the sender learns that
the message arrived while the app is closed. **[ext]**

1. The notification comes first: nothing of the receipt starts before iOS has it. If iOS ends the
   extension's time, the receipt is dropped. The receipt says that the message arrived, not that it
   was shown: a row that became the generic one while its picture loaded gets its receipt too.
2. It seals as the Share extension does, under the same fail-closed rules: an `accepted`
   conversation, the sender a member, not blocked and in `tofu` or `verified`, the sender's current
   list (`GET /v1/accounts/{id}/devices`) checked against the pin. It reads the session and the
   snapshot, the sender's `blocked` included, again right before it posts. Anything else sends
   nothing and shows nothing.
3. One try, within 5 s. It keeps no record and never tries again, whatever the server answers, and
   it leaves no `session-ended` mark.
4. One receipt at a time. Messages of one sender in one conversation that come meanwhile share the
   next one (`targets`). At most 20 receipts a minute for each run of the extension: the server's
   120 `control` and `self` bundles a minute (`messages-api.md` §15) are the account's, on all its
   devices, and the app's edits, unsends and reads need their part. An app refused with
   `rate_limited` sends the same item again after the time the server names.
5. The app sends its own `delivered` or `read` when it takes the message in, as if there had been
   none. A second `delivered`, from the app or from another of the account's devices, changes
   nothing.

### Handoff records [ext, app]

The Share extension sends to any accepted conversation in the snapshot, groups too, at the
membership version the snapshot holds; it creates no conversation and handles no commit (a
`membership_stale` leaves the record to the app). Its sends follow these
steps, and the app's own outbox follows the same rules:

The record's files and the app's import transaction are storage S6.20 to S6.22. The rules:

1. Every record directory holds a lock file. A process MUST hold an exclusive `flock` on it,
   taken without waiting, for every change to the record and for the whole of each send attempt.
   The kernel releases it when the holder dies, so a killed extension frees it at once; a process
   that cannot take it leaves the record alone.
2. Write the record (conversation, content, a fresh client id) by durable rename before any
   network call.
3. Seal the bundle, publish it into the record with its hash, then send. The stored bundle is
   immutable while its outcome is unknown (no answer, a timeout, a 5xx, a dropped connection):
   the next attempt, by any process, resends those exact bytes. Only an answer that proves nothing
   was accepted (`messages-api.md` §14) allows a reseal, which replaces the stored bundle before
   the next send.
4. The app imports a record whenever it can take the lock: content, payloads and the stored
   bundle, if any, go into `messages.sqlite` and its outbox in one transaction, and the record is
   deleted only after that commit. A record whose client id already names a message of this
   account (a placeholder does not count), or has a replay record (its `self` copy came first, or its message was deleted), is
   discarded, not imported (storage S6.21). The outbox
   resends a stored bundle unchanged, so the server's dedup key answers with the first `seq`; a
   record without a stored bundle was never sent, so the app seals it fresh with the same client
   id. A dormant sending device gets no `self` copy, so the record is the app's only source.
   When the extension had the server's answer it stores it in the record too (`sent.json`:
   `seq`, `accepted_at`), and the import settles the message with it instead of posting again.
5. Because every send of a client id carries the stored bundle, `id_reused` (same id, other hash)
   cannot happen in an honest flow. If it does, a bundle from this device with this id is
   committed (the dedup key includes the device), so the app treats the message as sent with the
   answer's `seq` and logs it.
6. An unsent item expires when its client id is 30 days old (410 `expired`, "Not Delivered"). A
   message of a chat of two that never left goes under a fresh client id before that (storage
   S6.14), so a long wait for a friend's device never ends here.
   Save for Later records (signed out, older builds) are a different record, read into the
   reading list by the app (storage S6.22).

## 15. Test vectors

`docs/messages-fixtures/protocol-vectors.json` holds fixed keys and inputs with expected outputs,
as hex. A throwaway Go program made them (standard library
`crypto/ed25519`, `crypto/hpke`, `crypto/sha256`, `crypto/sha512`, `crypto/hmac`), and every HPKE, Ed25519, SHA and HMAC value was then checked independently with
CryptoKit on macOS 27 (open, verify, hash; 38 checks): all passed. The wire fixtures carry their
own keys (`_keys`), and Go re-opened and re-verified `bundle-request.json`. The attachment vector was made with
CryptoKit's `ChaChaPoly` (Go's standard library does not export it). CryptoKit also refused an
all-zero `enc` (a low-order point), as RFC 9180 §7.1.4 requires. Since CryptoKit signs and seals with fresh randomness, signature and HPKE vectors
are verify and open vectors: an implementation passes by producing identical canonical bytes,
verifying every signature, and opening every `ct` to the expected `P`.

| Vector | Inputs | Expected |
|---|---|---|
| `ids` | two account ids | the DM conversation id; a UUIDv7 client id and its `sender_ts` |
| `device_list` | account key seed; version 1 (one device), version 2 (two devices) | both `DL`s and `list_hash`es; version 2's `prev_hash` is version 1's `list_hash`; both `sig`s verify |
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

### State tests (phase 1, from these rules)

Vectors cannot show sequences, so phase 1 writes these as scripted tests in Swift and Go, each
named here so the external review can check them: competing list publications (a losing `v+1`
shown by a hostile server; chain refusal; `changed`); a key replacement then a group bootstrap
across it; queue-relative revocation (an envelope before and after the `device_list` row, with
the list also learned out of band); a commit race (two admins, one 409, resealed send); a new
device's bootstrap from its first `commit` row; prekey retirement with a bundle in flight and
deletion at the watermark; a handoff record taken over after the extension is killed at each step;
a device's own `self` copy delivered twice under two `seq` values, for a message, an edit and a
reaction (one effect); a copy of a deleted message delivered late (no effect);
an NSE unsend rebuild with a `previous` from another sender (removed, not rebuilt); a forged
`ping` without a matching handle; a resend of a 15,000-byte body; the attachment framing at
lengths 0, 16, 65,552 and 65,553.

## 16. Limits and constants

Every value below goes in `FixedChoices` (app) and the server's constants, with this table as the
reason.

| Name | Value |
|---|---|
| `maxDevicesPerAccount` | 5 |
| `maxGroupMembers` | 32 |
| `maxEnvelopesPerBundle` | 160 |
| `paddingBuckets` | 256, 512, 1024, 2048, 4096, 8192, 16384; 32768 for `resend` only |
| `maxBodyBytes` | 15,000; 21,000 for `resend` |
| `maxTextScalars` | 4,000 |
| `prekeyWindow` | 7 days |
| `prekeyWindows` | 5; 27 with long keeping |
| `prekeyReplaceAhead`, `prekeyReplaceAge` | 15 days, 7 days (long keeping, §7 rule 1) |
| `prekeyGrace` | 10 min (server acceptance before `not_before` and after `not_after`, until retirement) |
| `prekeyHardDelete` | `not_after` + 30 days (182 with long keeping) + 1 hour; otherwise deletion follows the watermark (§7 rule 6) |
| `clockSkewAhead` | 10 min |
| `submitMaxAge` | 30 days (server) |
| `queueTTL` | 30 days; 182 with long keeping (server) |
| `recipientMaxAge` | 61 days; 213 with long keeping |
| `replayRecordTTL` | 213 days |
| `serverDedupTTL` | 37 days |
| `resendRequestsPerMessage` | 3, 24 h apart, within 7 days |
| `editWindow`, `maxEdits` | 15 min, 5 |
| `unsendWindow` (sender), `unsendAcceptWindow` (recipient) | 2 min, 24 h |
| `typingMaxAge` | 30 s |
| `snapshotMaxBytes`, `snapshotAvatarMaxBytes` | 1 MiB, 64 KiB |
| `attachmentChunkBytes` | 65,536 |
| `profileBlobMaxBytes`, `profilePadding` | 163,840; plaintext padded to a multiple of 1,024 (§9A) |

## 18. Failure handling (summary)

- Every recipient failure has a row in §11 and none blocks acknowledgement.
- Every server refusal names a code, and the sender's response to it, in `messages-api.md` §14.
- Key state `changed` stops sends to that account and hold its envelopes until the
  user decides.
- Extensions never write trust state; any doubt becomes "New message" or a handoff to the app.
