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

Comment writes authenticate with `auth.NeedBound`: a session bound to an enrolled device. Nothing
in `server/internal/comments` reads the device, and comments are not signed: the server names the
author from the session's account. The bound session is a default, not a need.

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
| First 5 s without the key | spinner, "Setting up Messages" | none |
| After 5 s, for as long as it takes | spinner, "Looking for your messages", one line: "They arrive on their own from a device that shares your iCloud Keychain." | **Start Fresh** (filled, primary) |
| Start Fresh tapped | confirmation, 3.3 | Start Fresh / Cancel |
| Working | spinner, "Setting up Messages", the button gone | none (seconds) |
| Done | the card goes; the list shows friends and groups; success haptic | none |
| Failed (offline, server) | the card as before, one line under the button | Start Fresh again |

- **The phone keeps looking while it asks.** After the 5 s it polls the Keychain every 2 s for as
  long as Plain is in front, and enrolls by itself the moment the key is there. The spinner beside
  the title is that search, so the card is alive. Check Again is gone: there is nothing to check
  that the phone is not already checking.
- **The ask stays.** Once asked, a return to Plain or a relaunch shows the choice at once
  (`StoredSession.keyAsked`), never the 5 s again. The phone still reads the server's list and
  the Keychain at every activation.
- **5 s** (`FixedChoices.messagesAccountKeyWait`, was 60): a key already in the Keychain is read
  in the first poll, before any card. A key still syncing can take minutes and nothing tells the
  phone it is coming, so a longer spinner only hides the action. Five seconds keep the choice
  from flashing at someone whose key lands just after sign-in. The search going on after the ask
  is what makes the short wait safe.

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

Line: **"Earlier messages won't be on this iPhone. Your other devices are signed out of
Messages. Friends see that your key changed."**

Buttons: Start Fresh (destructive), Cancel.

| Thing | After Start Fresh |
|---|---|
| Handle, member number, sign-in methods | kept (server) |
| Friends, groups, membership | kept (server); the list fills at once, without messages |
| Blocks | kept (server) |
| Earlier messages | not readable here: the history log is sealed under the old key. They stay on the other devices' own storage |
| Pins, unread marks, Read Receipts choice, cleared marks | dropped: the settings record is under the old key and is written anew |
| Verified marks this account gave its friends | dropped with the settings record; friends are `tofu` again here |
| Name and photo | asked once (existing rule) |
| Requests waiting in the old devices' queues | gone with those queues; a request not yet answered shows again only if the server still holds its `request_messages` row |
| Other devices of the account | signed out of Messages with "Messages was set up on another device". They keep their local messages. Signing in again there shows the same card |
| Friends who never verified this account | take the new key at once; quiet row "Ana's key changed." with Check Code |
| Friends who verified this account | hold: nothing goes to the new key until they tap Accept or check the code |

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

What the scan binds: `S` and `En` travel only through the camera, so only the device that
scanned can produce a blob the new phone opens, and the blob is tied to this account and this
device key. **The server** relays opaque bytes; it cannot read the seed, cannot forge a blob
(no `S`), and gains no new way to add a device: adding one still needs a list signed by the
account key. **Someone with only the email code** can show a QR code, and the owner would have
to point their own phone's camera at the attacker's screen and tap Allow. There is no remote
"Approve" tap to trick or flood.

A compared code on both screens (for a device that is not at hand) needs a commit-and-reveal
exchange so the server cannot search for a colliding key. It is more crypto for the rarer case:
step 3, if asked for.

### 3.5 Site Comments

The composer needs a bound session only because the server asks for one (1.5). Step 1 gives the
composer the route to the fix. Step 1b lets a signed-in phone that is still setting up comment:
the comment endpoints accept an unbound session of an account with a handle (bans and rate
limits are per account and unchanged), and the app treats a phone setting up as signed in for
comments. An app on an older server gets 403 `device_required` and shows the Finish route.

### 3.6 The App Review account

- A reviewer signs in with the review address and its fixed code. With the key absent: 5 s, the
  card, Start Fresh, ready. The sign-in's own re-authentication covers it; later, the fixed code
  works for the reauth too.
- A second reviewer on another phone does the same; the first reviewer's phone is signed out
  with the reason.
- **Plain Team** (`tools/plain-friends -review`) already takes a key change by itself
  (`pinList`). Two changes: in review mode it takes one only for `@plain.review`; and it greets
  per account key, not per account, so each reviewer who starts fresh gets the hello
  (`Welcomed` keyed by account id and key).
- The review notes gain one sentence: "If Messages says 'Looking for your messages', tap Start
  Fresh."

## 4. Threats, compatibility, server

### 4.1 Threat model

| Attacker | Can | Stopped by |
|---|---|---|
| Has only the email code (or the Apple sign-in) | Sign in, Start Fresh, take the handle's future messages from friends who never verified; sign the owner's devices out | Verified friends hold until Accept (`TrustPolicyTests.aVerifiedFriendsNewKeyHoldsUntilTheCodeMatches`); every other friend sees "Ana's key changed."; the owner's devices say "Messages was set up on another device" at once. Nothing earlier can be read: the history is under the old key |
| The server | Publish a list under its own key for an account | The same two defenses; unchanged by this work |
| Has an unlocked device of the account | Everything that device can | Out of scope |

**Not protected, by the owner's 2026-12-06 ruling ("hold only verified friends"):** a friend who
never checked the code sends to the new key without being asked. This is Signal's and WhatsApp's
behavior. The email inbox is therefore the account's weakest lock for unverified friends. Step 1
changes none of this: the replace path, its 5-minute re-authentication and the trust policy are
as shipped. It makes the path easier to find for the owner and an attacker alike; the attacker
was never stopped by its obscurity.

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

## 5. Build plan

1. **Step 1 (app only): never stuck.** 5 s then the ask; the search continues; the ask persists
   across launches; the card with Start Fresh in the Passport, the Messages list, the intro and
   the Site Comments composer; honest confirmation; the bot's per-key hello.
2. **Step 1b (server + app): comments with the session alone.**
3. **Step 2: Use My Other Device** (QR, sealed relay, migration 0030).
4. **Step 3:** the share extension's line and route; a compared code for a device not at hand.
