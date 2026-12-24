# A new device without the account key (2026-12-09, new-device-keys lane)

The owner signed in to an existing Messages account (the App Review account, by email code) on
his own phone. The account's key lives in another Apple ID's iCloud Keychain. The phone read as
stuck: "Messages is still setting up on this iPhone". He found the way out later ("oh I see I can
set up on this iPhone but it seemed kind of stuck"). His ruling: a common case, a release blocker,
"the keys thing needs to fix itself".

Code read at origin/dev `ec890a585`.

## 1. What exists today

### 1.1 Keys and what the server holds

- **Account key** (Ed25519): signs the account's device list. It lives only in iCloud Keychain
  (`secrets.store(key, account:)`, synchronizable). No other transport exists.
- **Device key** and prekeys: per device, device-only Keychain.
- **Server, per account:** `account_identity` (the public account key, list version and hash),
  `device_lists` (every signed list), `retired_account_keys`, `devices`, `prekeys`,
  `device_queues`, conversations and members, `accepted` (friendships), `blocks`,
  `request_messages`, and three sealed blobs it cannot read: `account_profiles`,
  `account_settings`, `history_logs`/`history_records`.
- **The sealed blobs** use keys HKDF-derived from the account key's private seed (protocol §9A,
  §9B, §9C). A phone without the old key can read none of them: no earlier messages, no pins,
  no Read Receipts choice, no verified marks, no name or photo.
- **What needs no key:** the handle, the friends and groups (server membership,
  `GET /v1/conversations`), the block list (`GET /v1/blocks`).

### 1.2 States and triggers (`MessagesSetupStep`, `enroll` in `MessagesEngine+Account.swift`)

The account is `.settingUp` while the session is signed in with a handle and not enrolled.

| Step | Trigger | Waits for | Ends |
|---|---|---|---|
| `publishing` | enrollment starts (sign-in, every activation) | the server | ready, or one below |
| `waitingForKey` | the server's list is signed by a key this phone lacks | iCloud Keychain, polled every 2 s | key arrives (ordinary enrollment), or 60 s pass (`messagesAccountKeyWait`) |
| `keyMissing` | the 60 s ran out | the person | Check Again (60 s more) or Set Up on This iPhone |
| `tooManyDevices` | 5 devices in use, none dormant | the person | Try Again |

**The wait runs again at every activation.** `resume()` calls `runEnrollment(replaceKey: false)`
each time Plain comes to the front, which sets `publishing`, then `waitingForKey` for 60 s. The
choice disappears for a minute every time the person returns to Plain.

### 1.3 The way out that exists: Set Up on This iPhone

`replaceAccountKey()` → `POST /v1/account/identity/replace` (protocol §6):

- A new account key, kept device-only (`pending-account-key.<id>`) until the server takes it,
  then written to iCloud Keychain.
- The server needs a re-authentication under 5 minutes old (a sign-in carries one; later the
  Passport asks for an emailed code or Apple's sheet). In one transaction it retires the old key
  for good, revokes every device of the old list, ends their sessions with `device_replaced`, and
  binds the caller to its new device id.
- **Other devices** show "Messages was set up on another device. Sign in again to use it here."
  They keep their local data.
- **Friends** (protocol §6 "Who waits", owner 2026-12-06): a friend who never verified this
  account takes the new key at once, with a quiet row "Ana's key changed." and Check Code. A
  friend who verified holds: nothing is sent to the new key and what it sends is held, until
  Accept or Verify ("Waiting for you to accept Ana's new key").
- **This phone** gets the friends, groups and blocks. It gets no earlier messages, pins, Read
  Receipts choice or verified marks. It is asked for the name once.

The engine path is sound and tested (`AccountLifecycleTests`, `ProfileSyncTests`,
`TrustPolicyTests`, `LiveRoundTripTests.newPhoneWithoutTheKeyOnTheLivePath`).

### 1.4 Why it read as stuck

1. **Nothing to tap for a full minute**, again at every return to Plain. The line promises
   something that cannot happen here: "Your key is on its way from your other device through
   iCloud. This can take a few minutes."
2. **The action is three taps deep and only in the Passport.** The Messages list shows a text
   line or "Open Passport"; then a list row "Set Up on This iPhone" styled like every other row;
   then a confirmation.
3. **The choice reads as a fault, not a step**: an alert cloud, "Your messages haven't come from
   your other device", and a first action that is Check Again.
4. **Site Comments has no route**: "Messages is still setting up on this iPhone. You can comment
   once it's ready." No button. It says the same in every step, the choice included.
5. **The intro's Messages step** offers only Check Again and Continue.
6. **The share extension** sees a phone setting up as signed out.

Screens of each state: `build/new-device-keys-proof/before/`.

### 1.5 Site Comments

The signed-in comment endpoints (post, delete, like, report, and the liked read) authenticate
with `auth.NeedBound`: a session bound to an enrolled device. Nothing in
`server/internal/comments` reads the device, and comments are not signed: the server names the
author from the session's account. The bound session is a default, not a need. The app asks the
same: `authorizedData(for:)` uses the bound token and throws while the phone is setting up.

## 2. How others handle a new device without the old key

Read 2026-12-09.

| App | New device, no old key | Approve from another device | Recovery | Reset |
|---|---|---|---|---|
| Signal | "Register without transferring": works at once, no history. Friends see "Your safety number with Ana has changed" and can keep writing. | Transfer needs both phones and a QR scan. | Backup with a recovery key. | Registration is the reset. |
| WhatsApp | Registers by SMS code at once, no history without a backup. Friends see "security code changed" only if they turned the notice on. | Linked devices: scan a QR on the phone. | Encrypted backup: password or 64-digit key. | Registration is the reset. |
| iMessage (Contact Key Verification) | Same Apple Account only; the account signing key rides iCloud Keychain. No path for another Apple Account. | By iCloud. | iCloud Keychain recovery. | Turning verification off and on. |
| Telegram secret chats | Device-only. A new device has none. | None. | None. | Start a new secret chat. |
| Matrix / Element | "Confirm your identity": use another device, or the recovery key. | Emoji or QR between devices. | Recovery key. | "Can't confirm?" → reset: "a new digital identity, and you can no longer access your message history". |
| Wire | Logs in at once as a new device, no history. Friends are told at the next message. | None needed. | Backup file. | None needed. |

What to take:

- **Signal, WhatsApp, Wire: the new device works at once.** No one waits on a key. The cost is
  said once, plainly. Friends get a quiet notice. This is the calm pattern, and Plain already has
  its friend side.
- **Element is the cautionary tale.** A screen that blocks until the person finds a second device
  or a recovery key is the screen people get stuck on. Its "Can't confirm?" reset is the way out
  and it is the smallest thing on the page.
- **A QR scan beats a typed or compared code** for moving a key between two phones in one hand
  (WhatsApp linking, Signal transfer): nothing to read, and the server never sees it.

Sources: [Signal: transfer or restore](https://support.signal.org/hc/articles/360007059752),
[Signal iOS transfer](https://signal.org/blog/ios-device-transfer/),
[WhatsApp security features](https://blog.whatsapp.com/new-security-features-account-protect-device-verification-automatic-security-codes?lang=en),
[Element: verify devices](https://docs.element.io/latest/element-support/device-verification/how-to-verify-devices/),
[Element: verification becoming mandatory](https://element.io/blog/verifying-your-devices-is-becoming-mandatory-2/),
[Apple: Contact Key Verification](https://security.apple.com/blog/imessage-contact-key-verification/),
[Telegram E2EE FAQ](https://tsf.telegram.org/manuals/e2ee-simple),
[Wire: new device notice](https://support.wire.com/hc/en-us/articles/115001894805-Will-I-be-notified-if-my-contact-starts-using-Wire-on-a-different-device),
[Wire: history](https://support.wire.com/hc/en-us/articles/207834645-Why-can-t-I-see-my-conversation-history).

## 3. The flow for Plain

One card, the same everywhere Messages is needed. It never shows a state without either motion
or an action.

### 3.1 The states the person sees

| When | Card | Action |
|---|---|---|
| Sign-in, the key is here (same Apple ID, iCloud Keychain synced) | none: straight to ready | none |
| First 10 s without the key | spinner, "Setting up Messages" | none |
| After 10 s, for as long as it takes | spinner, "Looking for your messages", one line: "They arrive on their own from a device that shares your iCloud Keychain." | **Start Fresh** (filled, primary) |
| Start Fresh tapped | confirmation, 3.3 | Start Fresh / Cancel |
| Working | spinner, "Setting up Messages", the button gone | none (seconds) |
| Done | the card goes; the list shows friends and groups; success haptic | none |
| Failed (offline, server) | the card as before, one line under the button | Start Fresh again |

- **The phone keeps looking while it asks.** After the 10 s it polls the Keychain every 2 s for as
  long as Plain is in front, and enrolls by itself the moment the key is there. The spinner beside
  the title is that search, so the card is alive. Check Again is gone: there is nothing to check
  that the phone is not already checking.
- **The ask stays.** Once asked, a return to Plain or a relaunch shows the choice at once
  (`StoredSession.keyAsked`), never the 10 s again. A new sign-in starts over. The phone still reads the server's list and
  the Keychain at every activation.
- **10 s** (`FixedChoices.messagesAccountKeyWait`, was 60): a key already in the Keychain is read
  in the first poll, before any card. A key made moments ago on another device usually syncs
  within that time, so a person on the same Apple ID is rarely offered Start Fresh at all. One
  that takes longer cannot be told from one that will never come, so a longer spinner only hides
  the action. The search going on after the ask is what makes the short wait safe. (Both
  reviewers asked for longer or a quieter button, for the person on the same Apple ID who taps
  too soon; the owner's finding was the opposite fault. Ten seconds, a filled button, and a
  confirmation is the balance; section 6 lists it for the owner.)

### 3.2 One entry point, everywhere

| Place | Today | New |
|---|---|---|
| Passport | status row, Check Again row, Set Up row | the card on top: status, the line, the filled button |
| Messages list, empty | title, detail, "Open Passport" | the card with **Start Fresh** |
| Messages list with conversations (a returning phone) | a text line | the same line; tapping it opens the Passport's card |
| A thread on a returning phone | as the list | unchanged; the list's line is the route |
| Intro's Messages step | status, Check Again, Continue | status, **Start Fresh**, Continue |
| Site Comments composer | a sentence, no action | "Finish setting up Messages to comment." with **Finish** → the Passport's card |
| Settings | the Passport row | unchanged: it opens the Passport's card |
| Share extension | the signed-out line | step 3 (another lane is redesigning the sheet) |

Start Fresh outside the Passport opens the Passport with the confirmation already up. The
Passport owns the re-authentication (the emailed code's alert, Apple's sheet), so every route
ends in the one place that can finish.

### 3.3 Start Fresh: what it does, and the one line

Confirmation title: **Start fresh on this iPhone?**

Line: **"This iPhone won't get your earlier messages. Your other devices are signed out of
Messages. Friends see that your key changed."**

It is true on a new phone (nothing earlier arrives) and on a returning one (what it already
holds stays; nothing more arrives).

Buttons: Start Fresh (destructive), Cancel.

| Thing | After Start Fresh |
|---|---|
| Handle, member number, sign-in methods | kept (server) |
| Friends, groups, membership | kept (server); the list fills at once, without messages |
| Blocks | kept (server) |
| Earlier messages | not readable here: the history log is sealed under the old key. They stay on the other devices' own storage |
| Pins, unread marks, cleared marks | dropped: the settings record is under the old key and is written anew |
| Read Receipts | a new phone starts at the default, On; a returning phone that held Off writes Off again (protocol §9B) |
| Verified marks this account gave its friends | dropped with the settings record; friends are `tofu` again here |
| Name and photo | asked once (existing rule) |
| Requests waiting in the old devices' queues | gone with those queues; a request not yet answered shows again only if the server still holds its `request_messages` row |
| Other devices, another Apple ID | signed out of Messages with "Messages was set up on another device". They keep their local messages. Signing in again there shows the same card; Start Fresh there keeps what the phone holds |
| Other devices, the same Apple ID | signed out the same way; the new key reaches them through iCloud Keychain, so signing in again enrolls them with no card |
| Friends who never verified this account | take the new key at once; quiet row "Ana's key changed." with Check Code |
| Friends who verified this account | hold: nothing goes to the new key until they tap Accept or check the code |

**What the line does not say, and why it is still honest.** A person reads one line. It names
the three things they would otherwise be surprised by. The rest is in this table and the
decisions entry. Two of them deserve a rule each:

- **Same Apple ID, slow iCloud Keychain.** The new key is written to this phone's iCloud
  Keychain, where it replaces the old one for every device on that Apple ID. Those devices keep
  their local messages and enroll again under the new key by themselves; the sealed history on
  the server can then be read by no one. The card's line ("They arrive on their own…") and the
  search that is still running are what keep such a person from tapping. Accepted limit.
- **Verified marks are gone on this phone.** They were in the settings record. A dishonest
  server could later swap a friend's key and this phone would take it with the quiet notice
  only. The friends' own marks for this account are untouched. Re-verify by Check Code.

**Two Apple IDs cannot share one account until step 2.** Each Start Fresh signs the other side
out and shows friends another key change. Step 1 says so in the line ("Your other devices are
signed out"); step 2 removes it.

### 3.4 Step 2: let another device in (design only)

For a person whose other device is signed in. Best with both in hand.

1. The new phone's card gets a second action, **Use My Other Device**. It shows a QR code:
   `account_id`, the new phone's device id and device key `Dn`, a fresh X25519 key `En`, and a
   32-byte secret `S`. None of it reaches the server.
2. The other device's Passport Scan (the scanner that adds friends) reads it and asks **"Let this
   iPhone into your messages?"** with Allow and Cancel. It refuses a code for another account.
3. Allow seals the account key's seed to `En`: X25519(`Eo`, `En`), HKDF with salt `S` and info
   `label("plain.devicejoin.v1") || account_id || Dn`, ChaChaPoly. It posts `Eo` and the sealed
   bytes to a relay row (`POST /v1/account/joins`, migration `0030_device_joins.sql`: account,
   new device id, blob, expiry 10 minutes, one per account).
4. The new phone reads the row, opens it, checks that the seed's public key is the key that
   signed the server's head list, stores it **device-only** (it must not enter another Apple ID's
   iCloud Keychain), and enrolls with the ordinary `POST /v1/devices`. History, settings and
   profile follow as for a same-Apple-ID phone.

To settle before step 2 is built (review, Codex):

- **A local key slot.** `Secrets.accountKey()` reads only the synchronizable item today.
  Step 2 adds a device-only item, read first, written by a join, deleted by Sign Out and by a
  replacement.
- **The relay's contract.** A random join id from the QR code names the row; a bound session of
  the same account writes it once; the unbound session whose device id it names reads it once
  (the read deletes it); 10 minutes, enforced by the server; a second join makes its own row.
- **No history across keys.** A returning phone uploads its recent messages to the history log
  again (`history_seed`). A phone that joins a key it never held must not do that: its store
  was written under another identity, and the device that let it in (or stole the account)
  would read them. Joining a key the store never pinned as its own skips the reseed.
- **The seal is HPKE in PSK mode** (RFC 9180, CryptoKit), `psk` = `S`, `info` =
  `label("plain.devicejoin.v1") || account_id || new device id || Dn`: no nonce or KDF of our own
  (protocol §3).
- **Allow is behind Face ID or the passcode**, and the QR code lives 5 minutes on the new phone.
- **The cap of 5** is checked before Allow, with the same words as setup.
- **Allow says what it gives.** The other device's question names it: "It will see your
  messages."
- **The scan is not proof of presence.** An attacker with the sign-in could send their QR code
  as a picture. The owner would still have to scan a stranger's code from inside the Passport
  and tap Allow. It is far harder than an Approve tap; it is not impossible.

What the scan binds: `S` and `En` travel only through the camera, so only the device that
scanned can produce a blob the new phone opens, and the blob is tied to this account and this
device key. **The server** relays opaque bytes; it cannot read the seed, cannot forge a blob
(no `S`), and gains no new way to add a device: adding one still needs a list signed by the
account key. **Someone with only the email code** can show a QR code, and the owner would have
to scan it with their own phone and tap Allow. There is no remote "Approve" tap to trick or
flood.

A compared code on both screens (for a device that is not at hand) needs a commit-and-reveal
exchange so the server cannot search for a colliding key. It is more crypto for the rarer case:
step 3, if asked for.

### 3.5 Site Comments

The composer needs a bound session only because the server asks for one (1.5). Step 1 gives the
composer the route to the fix. Step 1b lets a signed-in phone that is still setting up comment:
the five comment endpoints accept an unbound session of an account with a handle (bans, rate
limits and the in-transaction session check are per account and unchanged); the app sends
comment requests with the account's token (`boundToken` stays strict for Messages) and treats a
phone setting up as signed in for comments. An app on an older server gets 403
`device_required` and shows the Finish route. An unbound session lives 24 hours (auth §7), so
this covers the day of the sign-in, not a phone left unfinished for good: after that it is
"Sign in again", and the card.

### 3.6 The App Review account

- A reviewer signs in with the review address and its fixed code. With the key absent: 5 s, the
  card, Start Fresh, ready. The sign-in's own re-authentication covers it; later, the fixed code
  works for the reauth too.
- A second reviewer on another phone does the same; the first reviewer's phone is signed out
  with the reason.
- **Plain Team** (`tools/plain-friends -review`) already takes a key change by itself
  (`pinList`). Two changes: in review mode it takes one only for `@plain.review`; and it greets
  per account key, not per account, so each reviewer who starts fresh gets the hello
  (`Welcomed` keyed by account id and key, written once the hello was sent).
- The review notes gain one sentence: "If Messages says 'Looking for your messages', tap Start
  Fresh."

## 4. Threats, compatibility, server

### 4.1 Threat model

| Attacker | Can | Stopped by |
|---|---|---|
| Has only the email code (or the Apple sign-in) | Sign in, Start Fresh, take the handle's future messages from friends who never verified; sign the owner's devices out | Verified friends hold until Accept (`TrustPolicyTests.aVerifiedFriendsNewKeyHoldsUntilTheCodeMatches`); every other friend sees "Ana's key changed."; the owner's devices say "Messages was set up on another device" at once. The history log is under the old key, so the new phone reads nothing earlier. A verified friend who then accepts sends it the messages it was left out of since the change (protocol §6 rule 2), by their own choice |
| The server | Publish a list under its own key for an account | The same two defenses; unchanged by this work |
| Has an unlocked device of the account | Everything that device can | Out of scope |

**Not protected, by the owner's 2026-12-06 ruling ("hold only verified friends"):** a friend who
never checked the code sends to the new key without being asked. This is Signal's and WhatsApp's
behavior. The email inbox is therefore the account's weakest lock for unverified friends. Step 1
changes none of this: the replace path, its 5-minute re-authentication and the trust policy are
as shipped. It makes the path easier to find for the owner and an attacker alike; the attacker
was never stopped by its obscurity.

**Found in review, as shipped today, and not made worse by step 1** (server work, with step 1b):

- A session that signed in and never enrolled survives someone else's Start Fresh. Whoever
  holds the sign-in can make another at will, so ending it protects little; the replacement
  should still end every other session of the account, for a clean recovery.
- `identity/replace` has no limit of its own. Someone with the sign-in can replace again and
  again, signing the owner out and filling friends' chats with key-change rows. Limit: 3 a day
  per account, counted after the re-authentication.
- A dishonest server can show this phone a list under a key it does not hold, so the card
  appears, and Start Fresh then replaces the real key in this Apple ID's iCloud Keychain. The
  card cannot tell "no key here" from "another key here" in a way a dishonest server could not
  also fake. Accepted limit, with the server's other powers over an unverified account.

**Losing an account or history without meaning to:** Start Fresh is the only action that drops
anything, and it sits behind a confirmation whose line says what goes. The server's sealed
history stays; the old devices keep their local messages. A person on the same Apple ID whose
key is slow sees the search still running and the line that says messages arrive on their own.

### 4.2 Compatibility

- Step 1 is app-only. No wire change, no server change, no migration. Older TestFlight builds
  meet nothing new: a key replacement is the shipped `identity/replace`.
- `StoredSession.keyAsked` is optional; an older build ignores it.
- Step 1b: comment endpoints accept more sessions; older apps never send those. Deploy the
  server before the app; the app tolerates either order.
- Step 2: one additive migration, `0030_device_joins.sql` (production is at 29; shipped ones are
  never edited). New wire fixtures for the QR payload and the sealed blob.
- Privacy policy: step 1 and 1b change nothing the server stores or learns. Step 2 adds a row
  that lives 10 minutes; the sentence for both copies then: "When you let another of your
  devices into Messages, a sealed copy of your key passes through our server for up to 10
  minutes. We cannot open it."

### 4.3 States that could still read as stuck, and what holds each

| State | What holds it |
|---|---|
| The server cannot be reached during setup ("Setting up Messages") | step 1: setup tries again by itself every 10 s while Plain is in front (`messagesEnrollRetryDelay`), and at each return |
| The ask, more than a day old | the unbound session ends after 24 h (auth §7): "Sign in again", then the card again |
| Start Fresh in the intro with a sign-in older than 5 minutes | the line "Couldn't set up Messages. Try again." and Continue; the Passport's Start Fresh asks for the code |
| The key comes while the confirmation is up | step 1: a phone that became ready never replaces; Start Fresh then does nothing and the card is gone |
| Start Fresh fails | the card stays with its button and one line |
| Too many devices (5 in use, none dormant) | Try Again and one line, as today, reached from every place the card is. Start Fresh is not offered there, and the protocol's device picker (§5) is not built: step 3 |
| The re-authentication's emailed code does not come | the Passport's code alert has Cancel; the card stays |

## 5. Build plan

1. **Step 1 (app only): never stuck.** 10 s then the ask; the search continues; the ask persists
   across launches; the card with Start Fresh in the Passport, the Messages list, the intro and
   the Site Comments composer; honest confirmation; the bot's per-key hello.
2. **Step 1b (server + app): comments with the session alone; the replacement ends every other
   session and is limited to 3 a day.**
3. **Step 2: Use My Other Device** (QR, sealed relay, migration 0030).
4. **Step 3:** the share extension's line and route; a compared code for a device not at hand.

## 6. For the owner

1. **Ten seconds and a filled Start Fresh, or slower and quieter?** Both reviewers fear a person
   on the same Apple ID tapping before iCloud Keychain delivers, which costs the account its
   synced history. Recommended: as built. The card says the messages arrive on their own, the
   search visibly continues, and the confirmation names the cost.
2. **Unverified friends move to a new key with a quiet row only** (your 2026-12-06 ruling). With
   Start Fresh easy to find, the emailed code is the lock on those chats. Recommended: keep the
   ruling, and build the 3-a-day limit and the session clean-up (step 1b).
3. **Step 2 as a QR scan, not a code compared on two screens.** Recommended: the scan.
