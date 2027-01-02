# Messages: account data follows the account

Normative text for the wire
and the bytes is in `docs/messages-protocol.md` §9B and §9C and `docs/messages-api.md` §4B and §4C;
this note says why, how the parts fit, the conflict rules and the costs.

User data belongs to the account, never to
one device.

## 1. The answer in one paragraph

Two new account-owned stores, both sealed on the phone under keys that only the account key
derives, both opaque to the server:

1. **The account's settings** (§3): one small record per account, like the profile (§9A), read
   and written by revision. It holds what a person chose: Read Receipts, pins, "marked unread",
   deleted conversations and the people they verified or whose new key they accepted.
2. **The history log** (§4): an append-only, per-account log of every envelope the account's
   devices accepted, each sealed again under the account's history key. Every device uploads
   what it accepts, the server keeps one copy of each (record ids are deterministic), and every
   device reads the log behind its queue. A new phone or a reinstall reads it from the start
   (backfill); a phone that is already set up reads only what is new (live repair).

The transcript itself stays what it is today: the server's per-conversation `seq` orders it,
`(conversation, author, client id)` names each message, and the existing apply rules (newest
reaction by `seq`, text edits by `seq`, unsend wins, delete through a `seq`) make the result the
same whatever order the records come in. The log only makes sure that every device eventually sees
every record.

## 2. What already converges, and what does not

| Item | Live today | After this note |
|---|---|---|
| A message sent from any device | Sealed to every device of the account in the same bundle, the sender's included (protocol §8 "Required devices") | Same, plus the log for any device the sender did not know yet |
| Edits, reactions, unsends | Sent to the own devices too (`members`/`everyone` audiences, `self` copies) | Same, plus the log |
| Receipts for own messages | Sealed to every device of the author's account | Same, plus the log |
| Read position | Server, monotonic `account_read`, `read` event (api §7) | Unchanged (the phone fetches the summary) |
| Deleting a conversation | `sync delete_conversation` to the own devices | Same, plus `cleared` in the settings, so a new phone does not bring it back |
| Friends | The peers of active DMs on each phone | The server's friendships (`GET /v1/friends`), so a deleted chat leaves its friend a friend |
| Deleting one message for me | This phone only; the log brought it back on a new phone | A deletion record in the log (§4.3b): gone on every phone of the account, one that signs in later too; its words leave the log |
| Read Receipts switch | `sync prefs`, needs a conversation to travel in; default On on a new phone | Settings record; Off until restored |
| Pins, "marked unread" | UserDefaults on one phone; memory only | Settings record, in the engine |
| Verified marks, accepted key changes | One phone only | Settings record: the other phones follow |
| Friends' names | One-time `profile` bodies | Logged, and sent again when a friend adds a device or changes key |
| Group names | One-time `group_meta` | Logged, sent with every add and again when a member adds a device |
| Group photos | One-time `group_meta` (the photo's ref and hash, protocol §9) | Logged; the ref's file lives 30 days on the server, so the photo is also sent again, from a member's own copy, with every add, when a member (this account too) adds a device, and before the ref expires. A new phone shows it from the log while the file lives, else once a keeper (an admin, or whoever set it) is online |
| A request you sent | `outgoing_request` flag on one phone | Read from the server's member state at bootstrap |
| History on a new phone | None (v1 limit, M11) | Backfilled from the log |

## 3. The account's settings record

**Why a record and not messages.** A setting has no conversation to travel in (`sync prefs` with no
conversation was this device's alone), and a new phone must know the current value at once, not
replay years of changes. A record read by revision gives both.

**Key.** `settings_key` = HKDF-SHA256 over the account key's private seed, salt = `account_id`,
info = `label("plain.settingskey.v1")`, 32 bytes; `key_id` as §9A. Sealed exactly like the profile
blob (ChaChaPoly, random nonce, aad with its own label), padded to a multiple of 1,024 bytes.

**Contents** (strict JSON, unknown members kept and written back):

| Member | Meaning | Merge |
|---|---|---|
| `read_receipts` | bool | last writer |
| `pins` | ordered conversation ids, in the order the grid shows them; a phone pins at most 9, but the record keeps every pin two phones made at once (the grid shows 9, the rest come first among the rows) | per op: a pin goes to the end (one already pinned keeps its place) and never cuts another, unpin removes, a reorder (`pinOrder`: the pinned ids in the order the person left them) puts the chats it names that are still pinned in its order, in the places they hold; a chat it does not name keeps its place, and it pins nothing. Two phones reordering at once: the order written last wins for the chats it named. Every op is idempotent alone and in sequence (a pass may apply the pending list twice) |
| `unread_marks` | conversation ids | per op: add or remove |
| `cleared` | conversation id → `through_seq` | the larger `through_seq` wins |
| `cleared_by` | conversation id → the id of its latest delete (the `sync` message's `delete_id`) | last writer |
| `trust` | account id → `{"key": fingerprint of the accepted account key, "verified": bool, "auto": bool}` | last writer per account, except that a key taken by itself (`auto`, "hold only verified friends", protocol §6) never replaces an entry someone verified, and a person's choice replaces a verified entry only when it was made against that one |
| `reaction_uses` | emoji → seconds of its newest uses (at most 8), for the 24 emoji used last: what the quick reactions learn (decisions.md) | not an op: a phone's uses not yet written wait in `settings.reaction_unsent` and each write puts them on as a union of times, then the same cut; the phone then reads the record's value with its unsent on top |

**Writes are operations, not snapshots.** A device keeps its pending operations (pin, unpin, mark,
unmark, clear, read receipts, trust) until the server takes a write. To write, it reads the record,
applies its pending operations on top, and writes with `base` = the revision it read; a
`revision_conflict` reads again and re-applies. So two phones that pin different chats at the same
moment both keep their pin, and no write ever undoes another device's change it did not see.

**Live.** A write makes the server send `settings` (`{"revision"}`) to the account's other open
streams; they read the record again. Every device also reads it at every connect (an activation,
a reconnect), which also writes a change whose write failed.
A pass that got no answer, a 5xx or a 429 goes again by itself while Plain is in front, after 30, 60,
120, 240, then every 480 s, a 429 not before its `Retry-After`. After no answer it goes within 1 s
once the server may be back (`docs/messages-storage.md` S6.15), early at most once in 30 s. Any other
refusal waits for the next connect, event or change. The changes wait in the store meanwhile.
Until a sign-in's first answer, a read that got no answer goes again after 0.5, 1, 2, 5 and 15 s
first, once each; a failed write, a 5xx or a 429 keeps the waits above. The first record stored ends
that, over a relaunch too, and so does an answer with none or with one this phone cannot read
(`settings.answered`, the sign-in's token id).
Reading applies the whole record: pins and marks become exactly the record's, `cleared` deletes up
to its `seq`, `trust` marks contacts whose pinned key matches as verified and accepts a pending key
change whose candidate key matches.

**One deletion rule.** A delete reaches the account's other devices two ways: the
record's `cleared` and the deleting phone's `sync` message. Both run the same step: when
`through_seq` is above the conversation's `cleared_seq`, the messages through it go, and the chat
leaves the list when nothing past them is left (`last_seq <= cleared_seq`) and no message of this
device is still on its way there. A message on its way whose answer gives it a `seq` at or below
`cleared_seq` goes then, by the same step (storage S6.15). Whichever comes first, the other then changes nothing; a new
phone gets the same from the record. The delete's id (`delete_id` in the sync, `cleared_by` in the
record) tells a device that the two are one delete: the Plain Team help log on it is erased once
per delete, never twice for one, and two deletes with the same cutoff stay two (review r28,
decisions.md). A sender without ids leaves the old rule: the sync always owes that erase, the
record only when it clears more.

**A new delete at the same point.** Each device keeps the
ids of the deletes it knows of, per chat by its server id, with their cutoff (`chat_delete`),
whether or not it holds the chat. A delete whose id is new here also runs the step when its
`through_seq` equals `cleared_seq`: a chat deleted here, started again, then deleted on another
phone at the same point (no message since) goes here too. An id applied before
changes nothing again at that point or below it, so the record read again never deletes a chat started again after that
delete. The two ways can carry different cutoffs: the `sync` has the deleting phone's, the record
the larger of it and an earlier delete's. An id that comes with a `through_seq` below
`cleared_seq`, while the chat is here and not deleted, deletes nothing and is marked as not applied
(cutoff `-1`); when it comes again with a `through_seq` that reaches `cleared_seq` it is new. Above
`cleared_seq` the step runs whatever the id. The mark ends when any delete takes the
chat, here or from another device: a chat started again after that is newer than both. An id noted
with any other cutoff counts as applied, also one an older Plain noted without applying it: where
that is unclear, nothing is deleted. An older Plain takes a marked id as seen. A new id counts so only once the device knew of an earlier delete of the chat: a device
from before these ids takes the record's last delete as applied, never as new. A device that never held the chat (a new phone) still knows the account deleted it: the
chat shows as deleted before (`wasCleared`: the help chat started again waits for no welcome),
and a DM it makes again starts past the cutoff, so the record read later keeps it.

**Friends.** A friend is account data: the friends list is the server's
(`GET /v1/friends`, api §8 "Friends"), read with the account's data at each connect and kept in
the store, joined with the device's active DMs. Deleting a chat, here or on another phone, leaves
the friend a friend on every phone (New Message lists them; a tap starts the DM again).

**Sign Out with changes not taken yet.** Sign Out first sends what the account does not have yet:
pending settings operations, history records and forgets, a saved name. What could not go
(offline) stays beside the pending sign-out's token (sealed under the account's keys; settings as
operations), and the sign-out's retry sends it with that session before ending it. The session,
and the device's entry in the list, stay until then.

The seed rides the same leftovers. Messages still waiting in `history_seed` (history from before
the log, not yet sent up as snapshots) are read in the same transaction as `history_out` and go
into the leftovers as sealed snapshot (or unsent place) records, so a seed write that fails during
Sign Out's last flush loses nothing. They are sealed under the account's key and sent only with
that account's own sign-out token: another account signing in on the phone never reads, sends or
deletes them, and its log never holds them. Ids are the records' own, so the account's log keeps
one copy even when the phone signs back in to the same account. A failed read of `history_seed`
defers Sign Out (nothing is erased) and it runs again on recovery; a record that cannot be sealed
follows the `history_out` rule (`FixedChoices.unsendableHistoryRowSealAttempts`). Deleting the
account ends the sign-out token, and its leftovers go with it.

**Read Receipts (M18).** A phone that has not read the record yet treats the switch as Off: it
sends no `read` receipts and shows no one's Read, and the Read Receipts row says Off; a choice
made on that phone is in force at once. Turning the switch Off also deletes the `read`
receipts still waiting in the outbox. While it is Off, others' Read shows as Delivered (the rule
is mutual).

## 4. The history log

### 4.1 What a record is

A record is one envelope this account accepted, as it was opened: the signed header `H`, the body
and the sender's signature, plus the row's `seq` and server time. Every own device that accepts
the same envelope makes the same record id:

`record_id` = HMAC-SHA256(`history_id_key`, `label("plain.historyid.v1") || conversation_id ||
u64 seq || sender_account || sender_device || client_id`)[0:16]

with `history_id_key` = HKDF(account key seed, salt `account_id`, info
`label("plain.historyidkey.v1")`). The server cannot link ids across accounts or guess them.

A second record kind, **snapshot**, carries one message as a device stores it (author, client id,
`seq`, times, kind, text, card fields, reply target, reactions, edit count, unsent). Devices write
snapshots once, for the history they held before the log existed, so the first new phone after
this release still gets the old chats. A snapshot only fills a message that is missing; an envelope
record always wins over it.

What is recorded: `text`, `card`, `media`, unknown message kinds, `reaction`, `edit`, `unsend`,
`receipt`, `profile`, `group_meta` and `sync`. Not recorded: `typing` (never queued),
`resend_request` and `resend` (repairs between two devices; the message a `resend` brings is
recorded like any other, under its own id), `met` (shows nothing), anything that
failed to open (another own device may have opened it and recorded it), commits (the server keeps
every commit for the conversation's life; a device fetches them, protocol §10).

### 4.2 Sealing

`history_key` = HKDF(account key seed, salt `account_id`, info `label("plain.historykey.v1")`).
Blob = `u8 1 || key_id || nonce(12) || ChaChaPoly(plaintext) || tag`, aad =
`label("plain.history.v1") || account_id || record_id || u8 1`. The plaintext is padded to the
envelope buckets (protocol §8: 256 to 16,384 bytes; a snapshot with a long card can need 32,768),
so the server learns no more than it learns from the queue. The aad binds the blob to its id, so
the server cannot move a blob under another id.

### 4.3 Writing

In the transaction that applies an accepted envelope (from the queue, or released from `held` or
`pending`), the device also writes the record's plaintext to `history_out`. An uploader sends
`history_out` in batches of up to 100 after each queue batch (`POST /v1/history/records`), and
deletes what the server took. On a slow link (a POST since the last upload took over a second)
records go singly, and so they do, 60 s later, after an upload the link cut off. The size grows
again (7, 25, 100) with uploads that arrive within half a second; a refusal does not change it.
History that goes up before a POST of at least 2 KB was timed, since Plain came to the front or the
network changed, begins with a single record too, so on a good link it costs at most three small
requests more. After 300 single records in an hour batches of 2 go instead, 12 s apart, so one slow
phone takes at most half of the server's 1,200 writes an hour, which are for the whole account, what
it forgets included. After a batch the link cut off, one record goes alone before the next. An
upload refused as too many goes again after the server's `Retry-After`, an hour at most; what is to
be forgotten is still tried first at every flush meanwhile. Refused as too many, it is asked for
again after `Retry-After` too, and sooner only with a new deletion, a queue batch or a connect. An
upload whose answer alone was lost goes again.
What a sign-out left goes up in the same sizes, but while a sign-in waits for it, a
small or cut-off upload is the last and the rest goes later. No upload starts while a message, edit,
unsend or reaction is due or on its way, but after 10 s of that one record goes; Sign Out's own
upload does not wait. The server inserts each id once (`ON CONFLICT DO NOTHING`); a second own
device's copy of the same record costs one request, not storage.

### 4.3a Forgetting

Unsend and Delete must take the words off the server's copy too, not only off the phones (storage
S10.4). A device that applies an unsend, or deletes a conversation (its own tap or a `sync
delete_conversation`), computes the record ids of the messages it erases (each message row keeps
its author device for this) and their snapshot ids, drops them from its own `history_out`, and asks
the server to delete them (`POST /v1/history/forget`). Every own device does the same when it
applies the same unsend or deletion, so a copy uploaded late by a device that was offline is
forgotten by that device right after. The unsend and the deletion records themselves stay: they
name a target, never its words.

### 4.3b Delete for me

"Delete" on one message is the account's, not the phone's. The deleting phone, in one
transaction, deletes the row, keeps the message's name (`message_deleted`: conversation ‖ author ‖
client id, its `seq`, when) and writes a **deletion record** (protocol §9C kind 4: conversation,
`seq`, time, author, client id; no words; id `HMAC(history_id_key, label("plain.historydeleted.v1")
‖ conversation ‖ author ‖ client)`) for upload; then it forgets the message's own records (§4.3a).
Every phone applies a deletion record as soon as it reads it, whether or not the conversation is
there yet: the message goes if it is there, its records are forgotten again, and its name is kept.
Every insert path checks the name first (queue and log envelopes, snapshots, unsent places, an
edit's record, a placeholder), so the order never matters.

- **Why the log and not the settings record.** The settings record is one blob of at most 64 KiB,
  so a list in it needs a count cap, and a phone that missed more deletions than the cap would
  keep the older messages. The log has no count cap. Its per-account 64 MiB trim drops the oldest
  records, but every phone keeps the names it applied, and when a read's `floor` rises past the
  one it last saw it sends them all up again (an id still stored costs nothing; a trimmed one is
  stored anew at the head). So a deletion stays in the log while any phone of the account keeps
  it. It is read by every phone, new ones from the start, in the same linear pass.
  Not a `sync` message either: a shipped build's body parser refuses an unknown `sync` op as
  malformed, and a phone away past the queue's 30 days would never get it.
- **What the server sees.** A 256-byte sealed record, like a receipt's, and a `forget` of a few
  opaque ids, as for an unsend. Never which message, which conversation or any words. No new route.
- **Growth.** One record per deleted message in the log (`forget` takes back the message's larger
  records, so the log shrinks), one row of about 70 bytes on each phone; a deleted conversation
  drops the rows its range covers. The 64 MiB log trim bounds the records (about 120,000 deletion
  records if nothing else were stored).
- **Offline, two phones at once, a phone away for months.** The record waits in `history_out` and
  goes at the next upload; two phones deleting the same message make the same id, stored once; a
  phone that was away reads the record from the log when it is back, whatever the queue kept.
- **Late copies.** A copy of the message uploaded late is refused while the server remembers the
  forgotten id (at least 90 days, api §4C); after that a phone that holds the name skips it and
  forgets it again. A server restored to before the deletion lost its record: a phone that finds
  the log behind its cursor, or signs in again under a new device id (every phone does after a
  restore), sends every deletion it keeps up again. A phone that uploads a late copy (it was away
  and had not read the deletion yet) forgets it itself once it applies the deletion.
- **Older Plain.** A build without this rule skips kind 4 (an unknown kind, protocol §9C), marks it
  seen and shows the message until it updates; nothing it does undoes a deletion. The update's
  store migration (`m10.deleted-for-me`) makes the phone read the log once more from the start for
  kind 4 only (linear, once, resumable), so it applies what it skipped.

### 4.4 Reading: backfill and live repair are one loop

Each device keeps a cursor, the highest log position it has read. After its queue is drained
(at every connect), and whenever the stream says `history` (another device added records), it
reads `GET /v1/history/records?after=<cursor>` page by page to the head. On a link the queue or an
earlier page has shown to be slow (api §6 "Page size in bytes"), a page is half the size of a queue
page, starts at least 12 s after the one before (at most 300 of the account's 600 reads an hour),
and first lets a queue read and texts being sent go, for up to 10 s. A page whose connection never
came up goes again in the same pass, four times in a row at most: the stream outlives a short
silence, so no connect would start the read again. A pass that ends below the head is not complete,
and the next goes on from the saved cursor. For each record:

1. Skip ids it wrote or read before (`history_seen`).
2. Open the blob: version 1, its `key_id`, the AEAD. Parse the plaintext. Check the record id
   equals the one computed from the opened fields, `recipient_account` is this account,
   `SHA-256(body)` = `body_hash`, `sender_ts` equals the client id's time, and the sender's
   signature verifies under a key from the sender's list chain. Any failure: the
   record is skipped and logged. A blob under another `key_id` (a replaced account key) cannot be
   read by design (§6 rule 5): that history is gone, as for the profile.
2a. **A sender device this phone has not learned**: it was added while
   this phone was offline past the queue's 30 days, the sender changed key, or the sender's chain
   is longer than one page. Once per pass per sender, the phone fetches the sender's current list
   (offered to the pin like any list) and then every earlier list, page by page. Three outcomes:
   - a key: check the signature as above;
   - the sender's new list or key waits for Accept: the record is **parked** in `history_wait`
     (seen, so the log is not read for it again) and tried again as soon as that sender's pin
     changes: a list arrives, or the person taps Accept (`writePin` marks it ready);
   - final: the server refuses (404: an account deleted more than 90 days ago, whose keys the
     server removed), or no list of the chain has the device. The record is skipped and the
     loop reads on. One exception: a receipt from an account gone with its keys still applies
     (no words; the record is the account's own), so Delivered and Read match on every phone. Only no answer (no network, a 5xx, a 429) stops the pass with the cursor
     before the record. One unreadable sender can never hold back the rest of the log.
3. The conversation must be known (its commit chain bootstrapped from the queue). If it is not yet,
   the record waits in `history_inbox` and is applied when the conversation appears.
4. Apply it with the same code as a queue envelope, in history mode: no queue cursor, no receipts,
   no read position, no notification. It leaves the conversation's `ingest_seq` alone (that is the
   queue's own place, which a membership chain read back from the store trusts); `last_seq` follows
   the message. The replay record is written, so the same envelope from the queue later is a
   duplicate.
5. Save the cursor with the page's last position after the page commits. A quit resumes from there.
6. **Unread**: a restored message from someone else counts as unread when its
   `seq` is past the account's read position for the conversation (`GET /v1/unread` `reads`), the
   same rule every device of the account follows. At the end of a pass that applied anything, the
   phone reads the positions, then recounts the touched conversations, so the badge never shows
   old history first. The touched conversations are kept (`history.recount`) until a read of the
   positions answers, now or at a later connect: a failed read never counts them against a
   position the phone does not have yet. A chat read on the old phone is read on the new one; one never opened keeps
   the count it has everywhere else. Snapshots follow the same rule.
7. **A snapshot of a message that is here** only adds what is newer: receipts go up, an edit past
   the last one applied sets the words, a person's newer reaction replaces theirs.

**A restored server** (operations 7.4) puts the log back to an earlier point: its `head` drops
below the cursors, and the records after the restore point are gone. A device whose cursor is past
the `head` reads the log again from 0; every phone signs in again after a restore, and a device
that comes back under a new device id also reads from 0 and sends the last 35 days of its
messages up again as snapshots, with the place of each unsent one as an **unsent place** record
(kind 3, its own id: the unsend forgot the snapshot id). Ids already applied are skipped, so this
costs one read of the log, once.

**Housekeeping.** An effect parked for a message that never comes (a receipt from the log whose
message was unsent, say) goes 213 days after it was parked (storage S13.3). Uploads wait 3 seconds
(`FixedChoices.messagesHistoryUploadDelay`), so a burst of stream rows goes up as one request.

**What the person sees meanwhile.** From the enrollment until one pass has reached the head after
the queue was read to its end, this read is owed (`FirstHistoryRead`: `engine_value`
`history.resend-deletions`, then `history.first`), and an empty list or chat says that it loads, or
why it does not (docs/state-rules.md). A phone enrolled by a build without the mark owes nothing.

Backfill is this loop on a device whose cursor is 0. A phone already set up runs the same loop and
finds only the records its own queue missed: the seam between "before I enrolled" and "after"
does not exist, because both come through the same idempotent apply.

### 4.5 Why the result is one coherent transcript

- **One order.** Every message has the server's `seq` from the bundle that carried it, the same
  number on every device; the list sorts by it. A device never invents an order.
- **No duplicates.** A message is unique by `(conversation, author, client id)`; an envelope by its
  replay key; a record by its id. Each of the three paths (queue, log, own send) checks them.
- **No gaps.** Every envelope accepted by any own device lands in the log. A device that missed one
  live (enrolled a minute before a friend learned of it, offline past the 30-day queue expiry, a
  reinstall) reads it from the log.
- **Effects in any order.** An edit, reaction or unsend whose message is not there yet waits in
  `pending_effect` and applies when it lands (existing S6.6). A reaction applies only if its `seq`
  is newer than the person's last; a text edit changes the text only if its `seq` is newer than the
  last applied edit; an unsend erases for good; a deletion removes everything up to its `seq` and
  keeps it gone (`cleared_seq` and replay keys, R4).

### 4.6 Conflict rules (summary)

| What | Rule |
|---|---|
| Message order | Server `seq`; unsent-yet messages after every ordered one on the device that sends them |
| Same message twice | First copy wins; later copies only fill `seq` and time |
| Reactions | One per person per message; the highest `seq` wins, the account's own from two phones at once too (a phone's own reaction takes its `seq` when the server answers) |
| Text edits | The highest `seq` sets the text; each counts once toward the 5. An own edit whose `seq` is above one another phone of the account applied meanwhile sets its words again |
| Friends' names, group names | The newest: a name by its server time `at`, a group name by `seq` |
| Unsend | Terminal; a later edit or reaction of the message is dropped |
| Delete conversation | `max(through_seq)`; newer messages bring the chat back |
| Read position | Server maximum per account (unchanged) |
| Settings | Per operation; last writer wins per key, `cleared` by maximum |
| A snapshot and an envelope | The envelope wins; a snapshot creates what is missing, and on what is there adds only newer receipts, edits and reactions |

### 4.7 What the server learns

Per account: how many records, their padded sizes, and when they are written. It already learns all
of that from the queue. Record ids are keyed per account, so it cannot join two accounts' logs. It
never sees content, names, titles or which conversation a record belongs to.

### 4.8 Accepted limits

- The server can withhold records or serve an old prefix; it cannot forge, alter or move one.
  (The same holds for the profile, §9A.) A missing record means a missing message on a new phone,
  never a wrong one.
- History sealed under a replaced account key (protocol §6) cannot be read: there is no forward
  link from the old key.
- A conversation the account has left or was removed from is not bootstrapped on a new phone, so
  its records wait unused in `history_inbox`.
- A message the account's devices never opened (no device had the prekey) is not in the log.
- Edit history (the earlier texts behind "Edited") can differ between phones when edits arrive out
  of order; the current text and the count are the same.
- A deletion stays in the log while any phone of the account keeps it (a trimmed one goes up
  again). Only when every phone that applied it is gone (signed out, reinstalled after the record
  was trimmed) can the trim lose it; by then the message's own records were forgotten or trimmed
  first, so only a phone away the whole time, still holding its copy, could show it.
- Messages of an account deleted more than 90 days ago (its keys removed from the server) cannot be
  checked on a phone that never held them: the log skips them. Snapshots of them sent up after a
  restore still fill them in.
- A server restore loses the log's records after the restore point; the 35-day snapshots bring
  back the messages, their reactions, edit counts and receipts, and unsent places, but not the
  earlier texts behind "Edited".

## 5. Sizes, retention and cost

The Railway account has a hard $20 a month cap and today costs about $8 (review §4).

| Item | Limit |
|---|---|
| Record blob | 45 to 32,829 bytes |
| Upload | 100 records or 4 MiB per request; 1,200 requests an hour per account |
| Forget | 200 ids per request, counted with uploads |
| Read | 500 records a page; 600 pages an hour per account |
| Per record on disk | its blob plus 256 bytes for its row (tuple and two index entries); the caps count both |
| Per account | 64 MiB (about 87,000 messages at the usual 512-byte bucket). Above it, the oldest records go first; the read answer says where the log now starts (`floor`) |
| Whole server | 8 GiB, a running total kept by a trigger in 16 shards, no global lock. Only what a write adds counts (duplicates are free). Above it, uploads answer 507 `history_full`, sends are not affected; the server logs it |
| Settings record | 45 to 65,536 bytes; `GET` 240 and `PUT` 120 an hour per account |
| Deletion | Both go with the account (auth §8 step 3), in the deleting transaction |

Cost: Postgres storage on Railway is about $0.25 per GB a month. The worst case of the whole-server
cap is 8 GiB, about $2 a month; a realistic tester base (200 accounts, a few MiB each) is well
under $0.25. At the 5,000-account cap the 8 GiB server cap is 1.6 MiB an account on average, so `history_space` can fire before the account cap does. Writes are one small request per queue batch per device.

**Media.** Plain sends no photo or video messages yet; the only attachments are card pictures
(at most 2 MB, deleted 30 days after upload, api §9). A restored card keeps its sealed 2 KiB
thumbnail and its link, and fetches the full picture while the server still has it. When photo
messages ship, the device that has a photo marks it kept for the account (`POST
/v1/history/keep`), within a budget of 256 MiB per account and 4 GiB per server, oldest kept first
to expire; until then no bucket storage is added. This is the deferred part of this note.

## 6. Other account data

- **Friends' names (M25).** A `device_list` row that adds a device to a contact (or a key change
  the user accepts) sends this account's `profile` again to every active conversation with that
  contact. The new device learns the name; the others drop the repeat.
- **Group names (M25).** An admin who adds people sends the group's current name at the new
  version, so the new members see it. When a member adds a device, every admin device resends the
  name of each named group they share. The same name again is no new "named the group" line.
- **Blocks.** The server's list is the account's: after every enrollment, and when the queue lost
  rows to its expiry, a device takes it, unblocks included. Only after a server restore (the
  list's `restores` moved) does a device put back blocks it holds that the server lacks
  (operations 7.5).
- **A request you sent (minor).** At bootstrap a DM whose other member is still in `request` state
  on the server is an outgoing request, not a friend.
- **The profile photo.** Sent with the name (protocol §9 `profile`) as a sealed attachment of
  each conversation; friends keep the photo they fetched, and the sender uploads a fresh copy when
  a profile goes again within 7 days of the server's deletion, and at a connect for refs inside
  that margin, so new members and friends' new devices always find one (docs/decisions.md,
  "Messages: profile photos").

## 7. Tests

- Go flow tests: records upload, dedupe by id, paging and `floor`, the per-account cap, a foreign
  session, a deleted account; the settings record by revision and its stream event.
- Engine tests (fake server): settings restore on a new phone (Read Receipts Off until restored,
  pins, marks, deletions, verified marks); profile and group name resends.
- **Convergence under the hard cases:** a phone offline past the queue's 30 days while
  the friend changes key and the account adds a phone, a friend whose account and keys are gone,
  a server restore, and a phone added after it all: every phone ends identical, unread count
  included (`convergesThroughOutagesKeyChangesDeletionAndRestore`, run 20 times).
- **Convergence (owner):** three devices of one account and a friend. Interleaved sends from all
  four, edits, reactions, an unsend, a deleted chat; one device offline and back; a device enrolled
  midway; a reinstall midway. At the end every device of the account shows the same transcript:
  the same messages in the same `seq` order, the same texts, edits, reactions, unsends, read
  receipts and deletions. Deterministic: the fake server orders everything; the test waits on
  states, never on time.
