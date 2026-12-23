# Messages: one serialized path for trust decisions

Built 2026-12-22 on `messages-trust-serial`: the rule is `MessagesCore/TrustRule.swift`, the path
`MessagesEngine+TrustDecide.swift` (`settleTrust`). Section 11 lists where the code differs from the text.

Line numbers are for the files on branch `messages-write-gaps`, where `MessagesEngine+Trust.swift`
is the same as before that lane (`a12f39ba1`) and the same as in 1.0. Short names: `Trust`,
`Settings`, `Extras`, `Receive`, `History`, `Account`, `Outbox` are the `MessagesEngine+….swift`
files.

## 1. The problem

A decision about a friend's key uses three values:

- the **pin**: which key and device list this phone trusts (`contact.trust_record`, cached in memory);
- the **record**: the account's settings record, whose `trust` entry holds the choice made on any
  of the account's phones (`engine_value` `settings.record`);
- the **pending changes**: this phone's choices the server does not have yet (`settings.pending`).

They change separately. About 20 places read some of them, wait (network, disk), then save a whole
pin. What changed during the wait is written over. Section 9 lists the faults this makes.

Guards added one at a time did not close it: five rounds each found another gap
(`messages-trust-guards`). The fix is one path, not more guards.

## 2. The design

One function changes pins. It takes **events**, never pins:

```swift
func decide(_ events: [TrustEvent], also: (@Sendable (Database) throws -> Void)? = nil) async -> [TrustResult]
```

1. **Fetch first.** The caller has the network's answer before it calls. No network inside.
2. **One at a time.** Calls of a session run in the order they came. The next starts only when the one
   before has finished in memory too, failure included. The writer runs one transaction at a time
   anyway, so this costs no speed. It also means results cannot arrive out of order.
3. **One transaction.** For each event, in order, it:
   1. takes the pin, and only if the rule asks, the record's entry with pending changes on top;
   2. runs the pure rule (section 3);
   3. writes the new pin, its `key_notice`, `held_commit` and `history_wait` rows, and its settings
      operation, or nothing;
   4. runs `also`: work that must land with it (a queue row's cursor).
4. **Memory follows the commit.** Then the follow-ups the result names start (held messages, copies,
   account data, a settings sync).

The pin, the record and the pending changes are in the same database, so one transaction covers all
three. Nothing can change between the read and the write.

### 2.1 The cache

Pins in memory, kept events (2.3) and the marks of comparisons made (3.3) are one value, `TrustCache`,
on the session. Whoever replaces the store replaces it whole: enrollment (`Account` 1411, 1420), the
capture before a switch (`Account` 400-455), `LedgerRecovery` 517-540 and the erase at 662-672.

- A result or a read is taken only when the session **and** the store lease are the ones it began with.
  The session alone is not enough: the capture puts another store under the same session.
- A cold read (`pin(of:)`) fills the cache only when it is still empty for that account. A kept hold
  (2.3) is put on top of what it read.
- The capture and Sign Out wait for the `decide` calls under way before they look at the store.

### 2.2 When more is needed from the network

The rule can answer "I need the lists after version N", "the whole chain" or "the current list". That
event writes nothing. In a call with several events the others commit. The caller fetches and calls
`decide` again with the answer in the event. Everything is read again, so what changed during the
fetch counts. At most three rounds.

`also` is allowed only in a call with one event. It runs once, with that event's final answer, never
with a request for lists. A queue row is therefore never marked done before it is decided.

When the fetch fails:

- **No answer, a server error, a rate limit:** a queue row throws, waits and comes again, as other rows
  do (review M6). Any other event is "not stored" (2.3).
- **The server refuses:** the event is decided without the lists (rows marked "no chain" in section 3).

Each list keeps its own source. The row's queue number goes only to the list the row carried. Lists
fetched to fill the gap, and any after it, are out of band until their own rows come. Today all of
them get the first row's number (fault 9).

### 2.3 A refused write

| Event | When the store refuses it | What the phone does meanwhile |
|---|---|---|
| A person's act: Accept, a matched code, Add | It throws. Nothing changed, in memory or on disk, and nothing is kept | The old state stands. The person sees that it failed and taps again |
| A list or record entry that ends in a hold | Kept whole in memory, with its lists, and tried again | The pin counts as `changed` in memory: nothing is sent to it or shown from it |
| A `device_list` or `account_deleted` queue row | Not kept: the row is not done and comes again | The queue waits at that row. If it ends in a hold, that hold counts in memory |
| Anything else | Not kept: the next fetch brings it again | The old state stands. The caller is told "not stored" (5.2) |

**A person's act has one outcome, in the call that made it:** committed, or thrown.

- It is never in a shared list, so nothing can run it a second time, later, or on another state. A second
  tap is a new act, decided against what is true then.
- While it waits for lists, or behind a kept list that needs some, it lives in its caller's own call. When
  the lists are in, it is decided again from the current state.
- The session or the store gone meanwhile: it throws.
- It does not need the record to be safe. When the stored record was read and does not decode, its choice is
  made against this phone's own pending changes alone, else "nobody" (section 4), which never replaces
  another phone's check. Once a sync brought a record that decodes, a check of another key there holds
  this pin again (R5, R8). A read that fails still fails the act.

**What fails closed is a hold.** Memory may only be stricter than the disk, never more trusting. The one
exception to "memory follows the commit" is a refused hold.

- It stops sends, and outlives a change of session on the same account.
- It ends only when that same change is settled: its own list or entry, or its own row, gets its final
  decision, or a commit leaves the stored pin on that change, held or taken. A row about another change, and
  an act or a look that changed nothing, never end it. A list the server did not explain (L8) is no
  answer about it either. A friend can have several; the newest one shows.
- An Accept or a code check that is stored and took a change also ends the holds on lists of the same or a
  lower version: a fork can take the place of a held list, which is then never settled. Ending a hold takes
  nothing and trusts nothing. It only stops the wait, and the same list, offered again, is judged anew
  against the pin. A hold on a later list stays (lead, 2026-12-22).
- A new setup of this phone ends every hold and kept event of the own account.
- A write that fails after its session ended leaves its holds to the next session on the same store.
- A deletion of the account that commits ends it too: nothing is ever sent to a deleted account.
- Kept lists and entries run first, oldest first, in the next transaction for that account. At eight for
  one account a further one is not kept, but the pin stays held.
- The retry is the one drafts and receipts have (`retryOwedWritesLater`, with its growing waits), so a full
  disk is never tried in a tight loop.
- A process that ends before the disk takes a hold loses it. It comes back with the next list or record.

Before a capture of leftovers (Sign Out, a switch, a recovery) the calls under way end first. There is
nothing else to add: an act that committed has its choice in the pending changes, one that failed has none.

### 2.4 No work when nothing changes

Most fetched lists are the one the phone already has. No transaction starts when all of these hold: the
pin is cached; no `decide` is under way or waiting; the account has no kept event; there is no `also`;
and the event is one of

- a list out of band that is exactly the pin's newest, or exactly the candidate;
- a record entry that agrees with the pin (R2, R4), or R15 for a held one.

Then memory is what the disk holds, and the rule needs nothing else.

### 2.5 The record

- `settingsRound` can bring a record the disk refuses. The session keeps the **newest record seen**
  until it is stored. Every decision uses that or the stored one, whichever has the higher `gen`.
  `lastSettings` itself is set only after the commit.
- **The record cannot be read (an I/O error):** the transaction fails. A new key is not taken, a first
  contact is not pinned, and the caller is told "not stored". It is never "nobody checked".
- **The stored record does not decode:** it is dropped and a settings sync asked for. Decisions that need
  it wait for that sync; a person's act does not (2.3).
- **The pending changes do not decode:** set aside and logged, as today; otherwise nothing could ever be
  decided again. Friends checked on this phone are still protected by their pins.

## 3. The rule

A pure function in `MessagesCore`, `TrustRule.decide(pin:entry:event:context:)`. It returns the new pin,
the notice, the settings operation and the follow-ups. It uses `ContactTrust` for the list rules
(signatures, versions, forks, retired keys). They do not change, except that each list has its own source.

### 3.1 States and inputs

| Name | Meaning |
|---|---|
| none | No pin |
| T(K) | Key K trusted, nobody checked it here (`tofu`) |
| V(K) | Key K trusted and checked by code here (`verified`) |
| Hk(K→C) | Held: another **key** C waits ("Ana's identity changed.") |
| Hd(K→C) | Held: a **device** fork C on the same key K waits ("Ana's devices changed.") |
| Hr(K) | Held for **review**: K itself is the question ("Ana's identity changed.") |
| deleted | A mark on top of any state: nothing is sent. No event clears it |

H means all three. The reason is what the stored candidate already says: its prompt, and whether its
newest list is the pin's own. A `changed` pin stored without a candidate (an old build) is read as
Hr(K).

A hold remembers two facts. Today one flag stands for both:

- **friend checked** (`wasVerified`): someone checked some key of this friend, so the change waits;
- **pin checked** (new): K itself was V here, or E was `checked` K. Only this one may bring V(K) back.

The **entry** E is the record with pending changes on top, read in the transaction: none, or a key plus
one of `checked` (`verified`), `accepted` (a person, no code), `auto` (taken by itself). E is read only
for a first contact, a changed key or fork, a person's act, or the record itself. The account's own pin
never uses it.

The rows are tried in order. The first that fits decides.

### 3.2 Lists

"Quiet line" is "Leo's key changed." with Check Code, or "Leo's devices changed." without it. "Card" is
the waiting line with Accept, held messages, "Not delivered to Ana" and the list's key mark.

| # | State | Event | Entry | New state | Operation | The person sees |
|---|---|---|---|---|---|---|
| L1 | any | A list the rules refuse (bad signature, retired key, a removed device back) | – | no change | – | "Not delivered to …" on a send, as today |
| L2 | none | First list, key K | `checked` K | V(K) | – | nothing |
| L3 | none | First list, key K | `checked` J | as T(K) under R5, R7, R8; T(K) itself is never saved | – | the card, or the settled line |
| L4 | none | First list, key K | anything else | T(K); then R9 to R11 if E names J | see there | see there |
| L5 | any | The pin's or candidate's newest list, out of band | – | no change | – | nothing |
| L6 | any | A list this phone holds, from a queue row | – | same state; its removals get their place | – | nothing |
| L7 | any | An older list this phone holds, out of band | – | no change, "server behind" | – | as L1 |
| L8 | any | Versions missing, or a fork without the chain | – | needs the lists. No chain: no change | – | as L1 |
| L9 | T, V | Newer list, same key, follows the pin | – | same letter, new list | – | as today |
| L10 | T, V | New key C | `checked` C | V(C) | – | "You accepted Ana's new key." |
| L11 | T, V | New key C | `accepted` C | T(C) | – | "You accepted Ana's new key." |
| L12 | T(K) | New key C | `checked` any other key | Hk(K→C) | – | the card |
| L13 | V(K) | New key C | anything else | Hk(K→C) | – | the card |
| L14 | T(K) | New key C | anything else | T(C) | `auto` C, unless E is that already | quiet line |
| L15 | T(K) | Fork C on key K | not `checked` | T(K), list C | `auto` K, only if E is none | quiet line (devices) |
| L16 | T, V | Fork C on key K | anything else | Hd(K→C) | – | the card (devices) |
| L17 | H | A list D that follows the candidate, or another valid fork D | – | held with D: Hk if D has another key than K, else the kind it was | – | the card; its words follow the kind |
| L18 | Hk(K→D), just after L17 | – | `checked` or `accepted` D's key | as R12, R13 | – | the settled line |

L18 is only for a changed **key**. A device fork is never settled by an entry or a code.

### 3.3 The record

This runs for each entry of a record as it is adopted, and at L3 and L4. "Earlier" and "later" are places
in the friend's own chain: this phone's lists, else the server's chain checked link by link from
version 1.

| # | State | Entry | New state | Operation | The person sees |
|---|---|---|---|---|---|
| R1 | T(K) | `checked` K | V(K) | – | nothing |
| R2 | T(K) | not checked, K | no change | – | nothing |
| R3 | V(K) | not checked, K | no change | repair: `checked` K | nothing |
| R4 | V(K) | `checked` K | no change | – | nothing |
| R5 | T(K) | `checked` J, earlier than K | Hk(J→K) | – | the card |
| R6 | V(K) | J earlier than K, any entry | no change | repair: `checked` K | nothing |
| R7 | T, V | `checked` J, later than K | needs the current list, then L10. No answer, refused, or J still not in it: Hr(K) | – | the settled line, or the card |
| R8 | T, V | `checked` J, in no list, or no chain | Hr(K) | – | the card |
| R9 | T(K) | not checked, J earlier than K in this phone's own lists | no change | – | nothing: it was said when K came |
| R9n | T(K) | not checked, J earlier than K, known only from the server's chain | no change | `auto` K, once a shared chat is on this phone | quiet line, with the operation |
| R10 | T, V | not checked, J later than K | needs the current list, then L9 to L16. No answer: no change | see there | see there |
| R11 | T, V | not checked, J in no list, or no chain | no change | – | nothing |
| R12 | Hk(K→C) | `accepted` C | T(C) | – | "You accepted Ana's new key." |
| R13 | Hk(K→C) | `checked` C | V(C) | – | "You accepted Ana's new key." |
| R14 | Hr(K) | `accepted` or `checked` K | T(K) or V(K) | – | "You accepted Ana's new key." |
| R15 | H | anything else, `auto` included | no change | – | the card stays |
| R16 | none | any | no change; the first list reads the entry | – | nothing |

- A key copied from the record is never written back to it.
- **Comparisons are made once** (`trustReconciled`), to save fetches. The mark now names the pin's newest
  list, its state and the whole entry, and is made only for a finished answer that committed. Waiting for
  a shared chat (R9n), no chain (R11) and no answer are not finished. Any new pin for the account clears
  its marks. Today the mark names less, so a second check of the same key can be ignored.
- The check for a shared chat is a query in the same transaction.

### 3.4 A person's act, and the rest

| # | State | Event | New state | Operation | The person sees |
|---|---|---|---|---|---|
| P1 | Hk(K→C), Hr(K) | Accept of the list shown | T(C), T(K) | `accepted` that key | "You accepted Ana's new key."; what waited goes |
| P2 | Hd(K→C), pin checked | Accept of the list shown | V(K), list C | `checked` K, if E lacks it | the settled line; what waited goes |
| P3 | Hd(K→C), not checked | Accept of the list shown | T(K), list C | `accepted` K, only if E is none | the settled line; what waited goes |
| P4 | H | Accept of another list | no change | – | the card stays and asks about the newer one |
| P5 | none, T, V | Accept | no change | – | nothing: it was settled already |
| P6 | T(K), V(K) | Code of K matched | V(K) | `checked` K, if E lacks it | Verified |
| P7 | Hk(K→C) | Code of C matched, for that list | V(C) | `checked` C | Verified; what waited goes |
| P8 | Hr(K) | Code of K matched, for that list | V(K) | `checked` K | Verified; what waited goes |
| P9 | Hk, Hd | Code of K | no change | – | as today: a mismatch, or the card stays |
| P10 | Hk(K→C), Hr(K) | Add from a link that shows the key, not scanned | as P1 | as P1 | as today |
| P11 | Hd | Add | no change | – | as today: the chat opens, the card stays |
| P12 | none | Add with a list, code matched | V(K) | `checked` K | the friend is added |
| P13 | none | Add with a list, no code | L2 to L4 | see there | the friend is added |
| P14 | T(K), V(K) | Add with a list of K, no code | no change | – | the friend is added |
| P15 | T, V, H | Add or check of a key that is not the one asked about | no change | – | the check starts again, as today |
| S1 | any | Account deleted | same, plus deleted. With no pin the contact is marked, and made first when there is none; a first list later gives a deleted pin | – | as today |
| S2 | none | Account deleted, last list known | T(K), deleted | – | as today |
| S3 | any | Earlier lists that link to the pin | same, more history | – | nothing |
| S4 | H | Start-up look at holds | Hk, Hr: R12 to R14 if E fits. Else, if the friend was never checked, L14 or L15. Else no change | as there | as there |
| S5 | own account | Any list, the first one included | L1, L5 to L9 as they are; another key or a fork: H | never | as today |
| S6 | own account | Enrollment | replaced by the list just signed | never | nothing |

"The list shown" is the candidate's hash, carried from the card: read with the row, through
`MessageItem.KeyChange`, `MessagesService` and `acceptKeyChange` into the event. Read at the tap it would
be too late: a second change of the same kind can land between the drawing and the tap. When a hold gets a
new candidate its rows are published again, so the next tap fits.

P16 and P17 were rules for a kept check. No act is kept (2.3), so they are gone. A check of a key that is
not the one asked about is P15 or P9, always.

### 3.5 What must hold

The rule's tests check these over every state, event and entry, not only the rows above:

1. From V, or with E `checked`, a new key is trusted only by a person's act: Accept or a code here, or an
   `accepted` or `checked` entry for that key.
2. V ends only by a hold, or by a person's `accepted` entry (L11).
3. V(K) starts only by a code matched here for K, an entry `checked` K, or a hold that remembers K was
   checked.
4. An `auto` operation never says checked and never replaces a checked entry.
5. The same event twice gives the same state, and no second operation or notice.
6. A hold ends only by L18, P1 to P3, P7, P8, P10, R12 to R14, or S4.
7. A device fork ends only by Accept here, or L15's rule at start-up.
8. Every combination has exactly one first row.

### 3.6 Differences from today, to confirm

I recommend all of them.

**What a person can notice**

1. **`auto` never takes a checked friend's new key** (L13, R15). Today it does when the record names the
   key (`keyPolicy`, protocol §6). That needs an earlier lost mark, so it is rare.
2. **A later checked key stays** (R6). Today a mark for an earlier key holds it.
3. **Accept of a device change keeps the mark** (P2). Today it drops to unchecked, here and in the record,
   though the checked key is the same.
4. **Accept takes only the change that was shown** (P4). Today it takes the newest of the same kind.

**What nobody should notice**

5. A lost mark is written back to the record (R3, R6).
6. A first contact whose key the account checked is checked at once (L2). Today at the next record.
7. A held key that the record names is settled when its list comes (L18). Today at the next record.
8. An unchecked friend's new key found while history loads follows the policy. Today it is held until the
   next start (`History` 1664).
9. A `device_list` row whose missing versions got no answer waits. Today it is dropped until the next fetch.

Protocol §5, §6 and `docs/decisions.md` change with 1 to 4.

## 4. The settings operation

`keepSettings` writes the operation in the same transaction. The sync to the server is as today and runs
after.

One gap is not on this phone. The sync puts pending operations on the newest record from the server, which
may hold a mark another phone made meanwhile, and may do it twice when an answer was lost. Today `.trust`
replaces any entry. So the operation carries its **basis**, one of three:

- absent: written by an older Plain;
- "nobody": there was no entry when it was decided;
- the entry it was decided against.

"Nobody" must differ from absent. Else an Accept made with no entry would replace a mark.

Applied to an entry R:

| Operation | R | Result |
|---|---|---|
| `checked` K, by a person | not checked, or checked K, or R is the basis | K, checked |
| `checked` K, by a person | checked, another key, not the basis | R stays |
| `checked` K, a repair | R is the basis | K, checked |
| `checked` K, a repair | anything else | R stays |
| `accepted` K | checked K | R stays |
| `accepted` K | checked, another key, not the basis | R stays |
| `accepted` K | anything else | K, accepted |
| `auto` K | checked | R stays (as today) |
| `auto` K | anything else | K, auto (as today) |
| `.trust`, basis absent | any | as today |

When R stays, the next adoption runs 3.3 here. For two checks of different keys the friend's own chain then
decides, not the clock: the phone with the later key repairs the record (R6), and the phone with the earlier
one takes the later key (R7).

The leftovers sent after Sign Out go through the same function (`settingsRound`), so the same table.

The record's own format does not change. A phone on 1.0 still replaces a mark the old way until it is
updated. R3 and R6 put it back from any phone that has it.

## 5. Call sites

### 5.1 Places that write a pin (21) or a choice (3)

| Today | Becomes |
|---|---|
| `Trust` 312 `applyDevicesResponse`, deleted | S1, S2 |
| `Trust` 425, 431 `offerList`, first contact | L2 to L4 |
| `Trust` 455, 459 `offerList` | L1, L5 to L18 |
| `Trust` 508 `acceptCandidate` | P1 to P5, with the hash from the card |
| `Trust` 717 `acceptKeyChange` | The same, and it throws when it was not stored (2.3) |
| `Trust` 580 `applyKeyPolicyToHeld` | S4, all held contacts in one call |
| `Trust` 601, 608, 644, 661, and 623, 638 through `holdVerified` 709 | R1 to R16. `reconcileTrust`, `heldForVerified` and `holdVerified` go |
| `Trust` 877 `keepEarlierLists` | S3 |
| `Extras` 175, 180 `add`, new | P6, P12 to P15 |
| `Extras` 192, 201 `add`, contact and changed | P6 to P11 |
| `Extras` 205-216 `verified_at` and the choice | In the same transaction, for every matched code |
| `Receive` 936 `device_list` row | Section 3.2, own account included, with the row's commit in `also`. A row whose list does not parse is only committed, as today |
| `Receive` 954 `account_deleted` row | S1, with the row's commit in `also` |
| `Receive` 1342 bootstrap | S3 |
| `History` 1652 `historySender` | S3 |
| `History` 1664 `historySender` | Section 3.2 |
| `Account` 1420, 1421 enrollment | S6. Setup goes on only when it is stored |
| Choices: `Trust` 520 (`afterAccept`), 662, `Extras` 216 | Gone as calls. The operation is part of the decision |

Cache resets are in 2.1. `saveTrust`, `noteTrustChoice` and `keyPolicy` go. The setter of `trust` becomes
private to `TrustCache`, so the compiler finds any place this table missed.

The hash for Accept touches `MessagesEngine+Read.swift` 893-917, `MessageItem.KeyChange`,
`MessagesBackend` 177, `MessagesService` 937, `MessagesService+UI` 1302 and the preview backend. No text and
no layout changes.

### 5.2 Places that fetch, then decide

They keep their fetch and call `decide` with all the answers at once, in the order of the accounts:
`refreshDevices` 292, `prepareOutOfBandActors` 743, `loadPins` 766, `requirePins` 784, `Outbox` 729, 1308,
1347, 1367, 1816, `Receive` 1138, 1558, `History` 1638, `Typing` 190, 269, 287, `AcceptProof` 108, `Media`
1107, `Actions` 305, `Extras` 118.

They must handle one new answer, "not stored". Some of them take a missing key as final, so they must not
read it from memory as "no such device":

| Place | On "not stored" | Else |
|---|---|---|
| `requirePins`, `Receive` 1138, 1342, 1558 | throw: the row waits | a new chat dropped for good |
| `prepareOutOfBandActors` | false: what needs the commits waits | a group marked "Can't verify this group." |
| `historySender` 1638, 1652, 1664 | throw: the record waits | a history record skipped for good |
| `keepEarlierLists` | false: asked again | not asked again this run |
| Enrollment 1421 | throw: setup says it failed, as for any store error | an account ready with no own pin |
| `Outbox` 729 (`devices_changed`) | `.retry` with the send's own backoff | the same 409 in a loop |
| `Outbox` 1308 to 1367, 1816 | as offline | "Not Delivered" |
| `Extras` 118 and `add` | throw the store's error; nothing is kept | "doesn't match" for a good code |
| `Typing`, `AcceptProof`, `Media`, `Actions`, `loadPins` | as a fetch that failed | – |

### 5.3 Places that only read

They do not change: `historicalKey`, `currentActorKey`, `Opening.check`, `AudiencePlanner`,
`chain(of:)`, `Groups` 22, 137, 187, `Outbox` 1661, `Shared` 408 and 445, `reconcileKeyNotices`.
`ShareSend` 256-366 keeps its own pins for one send and never writes the store. The notification
extension reads the snapshot. No other process writes a pin.

`accountTrust` stays for tests and reads. No decision uses it.

## 6. Tests

**Unchanged and green:** `TrustTests` (Core), `TrustPolicyTests` 104-302, `KeyChangeRowTests`,
`NewDeviceKeyTests`, `TrustDeliveryTests`. Tests that call `reconcileTrust` or `saveTrust` get a small test
helper that sends the same event.

**New, on the pure rule:** one test per row of section 3, one per row of section 4, and the statements of
3.5 over all combinations.

**From `messages-trust-guards`:**

| Test there | Here |
|---|---|
| aHoldThatLandsDuringTheDiskReadStays | Carries over (2.1) |
| aHoldThatLandsDuringAComparisonStays | Carries over (2.2) |
| aCheckMadeWhileListsAreFetchedHoldsTheNewKey | Carries over (L13) |
| aKeyTakenFromTheRecordIsNotWrittenBack | Carries over: no operation is pending |
| acceptNeverTakesAnotherCandidate | Carries over (P4) |
| aLateAutomaticChoiceNeverReplacesThePersons | Reworded: 3.5 no. 4 |
| aMarkAdoptedDuringAChoicesWriteStands, aChoiceStillToBeWrittenNeverReplacesALaterMark | Reworded: the basis (section 4) |
| aMarkEndedByAWaitingChoiceStopsNothing | Reworded: E is the record with pending on top |
| aMarkAdoptedDuringTheReadCounts | Carries over |
| aVerificationThatCannotBeStoredIsStoredLater | Changed: it throws, nothing changed; a second try lands whole |
| anAcceptThatCannotBeStoredSettlesItsRowLater | Changed: it throws, the card waits; a second tap settles it once |
| aTrustChoiceThatCannotBeNotedReachesTheAccountLater | Changed: neither the pin nor the choice lands alone |
| aCheckTheDiskRefusedOutlivesALaterHold | Gone: a refused check was never made. The friend's next key follows the policy for the state that stands |
| aKeyThatFollowsAnOwedChoiceNeverReplacesAVerifiedMark | Carries over, both orders |
| whatIsOwedOutlivesTheSession | Carries over for a hold |

**New, on the engine:** a second decision while the first one's failure is on its way; a session that ends
during a transaction; a refused hold stops sends, also after the session is replaced; a refused
`device_list` row comes again, and one that needs lists is not marked done; bootstrap, history and
enrollment on a full disk; `devices_changed` on a full disk does not loop; an unreadable record; two phones
that check different keys, with a lost answer; Sign Out right after a refused act; the account's own pin; an
act that changed nothing leaves a hold; a server that shows an older record after a failed write.

## 7. Migration

None. No table or column changes. Two optional values are added inside values that exist:

- `basis` in a pending operation;
- "pin checked" in a held pin's candidate. Absent, it means no: an Accept of a device change held by 1.0
  gives T(K), as today.

An older Plain ignores both. Pins stored by 1.0 are read as they are. What a 1.0 fault already did to a pin
cannot be seen in it. R1, R3, R5 and R6 repair what the record and the pin still show between them.

## 8. Cost against today

Trust work only, counted from the code, **not measured**. The write of a friend's handle that comes with a
fetched list (`noteHandle`) stays as it is.

| Path | Today | With this |
|---|---|---|
| Open a chat, pins cached | nothing | the same |
| Open a chat, cold pin | 1 read per person | the same |
| Queue batch of messages, pins cached | nothing | the same |
| Queue batch, senders never seen | each: 1 cold read, 1 or 2 record reads, 1 write | each: 1 cold read. 1 write for all; more only when one needs lists |
| A fetched list the phone already has | nothing | the same (2.4) |
| `device_list` row, new device | 2 writes | 1 write |
| `device_list` row, new key taken | 2 writes, then 1 for the choice, 1 to 4 reads | 1 write |
| `device_list` row, new key held | 2 writes, 1 or 2 reads | 1 write |
| Accept, or a code | 1 to 3 writes, 1 to 4 reads | 1 write |
| Settings record adopted | each entry: a check in memory; a cold read if not cached | the same; a write only for entries that change something |

What runs inside the write, and how it is kept small:

- **The stored pin.** Decoding one checks the signature of every list in it (`ContactTrust(record:)`,
  `MessagesCore/Trust.swift` 625), which a long chain would make slow. So the write does not decode it. The
  cache keeps the hash of the bytes its pin came from. The write reads the row's bytes, compares the hash
  and uses the pin from memory. A cold pin is read first, outside. If the hash differs, the write stops, the
  pin is read again outside, and the call runs once more. With one writer path that should never happen.
- **New lists.** Their signatures are checked before the transaction. The rule gets the hashes that passed.
  The hash covers the signature (`SignedDeviceList.listHash`).
- **The record.** One JSON parse, at most 64 KB, once for all events of a call, and only where 3.1 says E is
  read. The pending changes are decoded with it.
- **The rows.** A changed pin deletes and writes its whole chain and its devices again, as today.
- Nothing runs on the main thread. Nothing is added at launch: S4 replaces a look that exists today.

Measure before the merge, against today, on a simulator: first contact, a group of 20 new people, a new key,
a pin with 100 lists that gets one more, and 200 pending changes. The two Messages cost suites must not move.

**Measured** 2026-12-22 against dev `bf1dceec1`: iPhone 17 simulator, one test Mac, in the order new, dev,
new, dev (`TrustCostTests`; ms per run, the lowest in brackets). The Mac was shared, and two runs of the same
code differ by up to a factor of two or more, so this shows no large change and proves no small one.

| Case | With this | dev |
|---|---|---|
| Pin with 100 lists, one more | 5.00, 3.38 (2.35, 2.44) | 3.24, 3.88 (2.31, 2.35) |
| First contact | 0.64, 0.96 (0.32, 0.52) | 0.30, 0.70 (0.26, 0.38) |
| Group of 20 new people | 16.85, 10.05 (9.30, 7.55) | 10.20, 13.66 (6.11, 7.90) |
| New key | 1.76, 1.36 (0.57, 0.59) | 1.53, 1.60 (0.46, 0.63) |
| New key, 200 pending changes | 4.25, 4.05 (2.14, 2.81) | 5.67, 4.64 (2.06, 1.60) |

First contact was slower in both pairs, by about 0.3 ms: for the end-of-work perf pass.

## 9. Faults in 1.0

Found by reading. The code is the same in 1.0, but none of these was run on 1.0. Number 1 was shown by a
test on `134a67cb6`, whose `offerList` has the same waits.

"Small fix" means it can be fixed alone in a 1.0 hotfix.

| # | Fault | Likely? | Small fix |
|---|---|---|---|
| 1 | A checked friend's new key is taken without asking | Rare by accident. A dishonest server can cause it | **Yes** |
| 2 | An unreadable record counts as "nobody checked" | Rare: needs a disk error | **Yes** |
| 3 | A hold is undone, or a check lost, during a comparison or a history fetch | Rare. Most likely on a new phone while history loads | **Yes** |
| 4 | An Accept replaces another phone's newer check, for the whole account | Rare: two phones, both used on the same change | In part |
| 5 | A cold read puts an old pin over a newer one | Very rare: milliseconds, mostly at launch | **Yes** |
| 6 | A decision mixes an old record with new pending changes | Very rare, mostly heals itself | No |
| 7 | A refused pin or choice write is lost at the next launch | Rare: needs a full disk | No |
| 8 | Accept takes a second change that came after the card was drawn | Very rare: two changes in a moment | No: it touches the UI's model |
| 9 | Removals in fetched lists get an earlier row's place | Rare: a phone that was offline over several device changes | No: it touches the list rules |
| 10 | A pin is read into the next session | Not shown: the code allows it, but I found no path in the app that does it | **Yes** |

Fixed for 1.0.1: number 1, and the late disk read of number 5. The three places of number 3 stay in 1.0.1:
the comparison after a first contact, the look at start (`applyKeyPolicyToHeld`) and the history fetch
(`historySender`). Here all three are closed: each only offers an event to `settleTrust`, which reads the
pin and the record again inside its own turn and write, so an old copy is never saved.

**1. `offerList` takes a checked friend's new key** (`Trust` 414-459).

1. Ana's list arrives with a new key, and versions between are missing. `offerList` copies the pin, T(K1),
   and asks the server for the lists between.
2. While that waits, the person scans Ana's code. The pin becomes V(K1).
3. The answer comes. The policy looks at the copy, which is not checked, and at the record. If the scan's
   choice is already noted, the new key is held, as it should be. If not, K2 is taken, and the save writes
   over V(K1).
4. Then one of two things happens. The scan's choice is noted for K1, and the next record applied holds K2
   again: messages sent until then went to K2. Or `add` reads the pin after it moved, finds K2 unchecked,
   and writes `accepted` K2 to the account: the check is lost on every phone.

So the list's answer must land in the moment between the scan's pin and its choice (two writes). A dishonest
server chooses when it answers step 1, and can try more than once. That is the case a check is meant to
stop. The person sees a quiet "Ana's key changed." and no card.

*Small fix:* just before each save after a wait, compare the pin in memory with the copy. Different: run
`offerList` again from the start, at most three times, then save nothing; the next fetch brings the list
again. No wait sits between the comparison and the change in memory, so it is exact for the pin. A mark that
only the record has by then is caught a moment later, when the adoption compares it with the pin (R5 today).
In `add`, note the choice only when the pin is still checked for the scanned key.

**2. An unreadable record** (`Settings` 303, 665, 961; `Trust` 420, 558). Ana was checked on another phone, so
here only the record knows. Her new key arrives. The read of the record or of the pending changes fails, and
`try?` turns that into "no entry". The policy takes the key. A record that does not decode is worse: it is
cached as empty for the whole session. *Small fix:* `accountTrust` throws when a read fails, and an undecodable
record is never cached. Both callers must handle it: the policy holds, and the first contact at 420 is not
pinned.

**3. Old pins saved after a wait.** Each reads the pin, waits, and saves its copy:

- `reconcileTrust` 644 and 661, after the server's chain and the check for a shared chat. At 661 a hold that
  landed meanwhile goes back to trusted.
- `historySender`, `History` 1652, after a fetch. A hold goes back to the old key, or a check made meanwhile is
  dropped. This runs while a new phone loads history.
- `applyKeyPolicyToHeld` 580, after reading the record; the first contact at 425, during its own chain fetch.

After a lost hold the new key is not trusted; the old one is. The next list brings the hold back. *Small fix:*
the comparison of 1, then start again. `reconcileTrust` must take its mark out of `trustReconciled` (616) first,
or the second run stops at once.

**4. Accept over a newer check** (`Settings` 133, 779, 865).

1. On phone A the person accepts K2 without a code. The choice waits for a sync.
2. On phone B the person checks K2 by code. The record says `checked` K2.
3. A syncs. It puts its waiting `accepted` K2 on B's record and replaces the mark.

B still knows. A, and any new phone, then take Ana's next key without asking. The same can happen inside
`noteTrustChoice` (653), in the milliseconds between its read of the entry and its write. *Small fix, in part:*
`accepted` K never replaces `checked` for the same K when it is applied. A mark for another key needs the basis.

**5. A cold read** (`Trust` 264, 284). Two callers miss the cache. One decides and saves a hold. The other's
read, which began before, ends after and puts the old pin in memory. The disk has the hold; memory trusts
until the next launch, or saves the old pin over the hold. *Small fix:* after the read, use the cached pin if
there is one.

**6. Mixed reads** (`Settings` 665, 1165). `accountTrust` reads the record and the pending changes at two
moments. `applySettings` passes entries read in its transaction to `reconcileTrust`, one after another, each
waiting. A choice made meanwhile is compared as an old one.

**7. Refused writes** (`Trust` 25, `Settings` 653). The pin counts in memory, the write is only logged, and the
next launch reads the old pin. A refused hold comes back as trusted for the old key. A refused check is gone,
and its choice too if that write failed.

**8. Accept of a later change** (`Trust` 717, `MessagesService` 937). The card shows one new key. A second one
lands before the tap reaches the engine. Both are changes of key, so the check of the kind passes and the
second is accepted. The person did not compare a key, so little is lost, but they never saw that change.

**9. Places of removals** (`Trust` 438, `MessagesCore/Trust.swift` 216-277). A `device_list` row needs missing
versions. The history answer holds every later list too, and all of them get this row's queue number. A device
removed by a later list counts as gone too early. Its messages between the two rows are refused.

**10. The next session** (`Trust` 240-286). Work bound to a session cannot write into another. A caller without
one could. *Small fix:* check that the session is still the one that asked.

**For a 1.0 hotfix:** 1 first, then 2, 3 and 5 in the same change, with the small part of 4 and with 10. 1, 3
and 5 share one idea: save only if the pin is still the one that was read. No string, no write and no wait is
added. 6 to 9 wait for this design. Nothing goes to `release/1.0.0` until 1.0 is released.

## 10. Order of work

1. The pure rule and its tests, in `MessagesCore`. Nothing uses it yet.
2. The basis (section 4). It stands alone.
3. `TrustCache`, `decide` and kept events. Move all writers in one change: two paths side by side would be the
   same fault again.
4. The hash for Accept.
5. Measure, then review.

Out of scope: a message checked against the pin in memory just before a hold commits is stored as
from before the hold, as today. The same holds for a send already on its way: it is sealed to the key the
person trusted, never to the held one, and the server may have it already, so it is repeated unchanged.

## 11. Where the code differs

None changes an outcome a person sees, except the third.

- **R7 and R10** take the later lists from the server's whole chain, already fetched to find the place of
  the named key, not from a fetch of their own.
- **L17:** a change of key that waits, followed by a fork back on the pinned key, becomes a device change
  (Hd). A review hold whose candidate leaves the pin's chain is settled only by Accept.
- **P8:** Check Code on a review hold answers "identity changed" when the code fits, so it can be settled
  there. Before, it was read as a device change, which no code settles. Missing in 3.6.
- **L6, L17:** a queue row's place is kept for the row's own list also when that list first waits as a
  fork, and is applied when it is accepted. The exhaustive test found it.
- **2.3:** a further list is its own kept event instead of joining the one before. The cap of eight is
  reached sooner.
- **2.5:** a stored record that does not decode is not deleted. Decisions that need it fail and ask for a
  sync, whose record replaces it.
- **3.3:** a record entry whose chain got no answer is judged as if the server had refused: a checked
  friend's pin waits for the person, never for the network.
- **2.1:** a turn decides all its events before it writes any, so a write that fails for one friend still
  leaves every hold of the turn in memory.
- **2.3, history:** a person's refused act was kept and tried again until 2026-12-22. Two reviews showed that
  most faults left came from that: an act run twice, or later against another state. The lead took it out.
- **2.5:** the newest record seen is also what the next sync builds on, though the write that followed it
  failed. An older copy the server shows then is not taken.
- **R5:** when the pin goes back to an earlier key, every removal it knows keeps its place in the queue, also
  one from before the list the pin goes back to. **The limit:** two devices that the held list still has, and
  that one later list dropped at different places, both get the earlier place. Some messages of the other
  one, from between the two places, are then refused, as from any removed device. None is wrongly
  accepted. A place for each of them would need a new stored value, right in every reader for good, for
  that one case (lead, 2026-12-22). One place in the queue and one time together give the start of the
  queue, because neither covers the other: more is refused, nothing wrongly accepted. A fork that takes
  the place of the waiting change keeps the earlier place in the same way, on each of its lists that drops
  such a device, also when that list's own row comes later.
- **S1:** the contact made to remember a deletion has no name, no pin and no chat. No list, search, count,
  settings record or other device gets it.
- **2.5:** a record seen and not stored is what a sync builds on whether its write failed or was never tried.
- **L5:** the pin's own newest list, out of band, is "no change" also while another list waits. The list
  rules alone called that "server behind".
- **L8:** a gap in the server's own answer is final when the pin has not moved back since.
