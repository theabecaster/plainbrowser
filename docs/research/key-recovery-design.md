# Messages on a new device: the whole journey (2026-12-09, key-recovery-design lane)

**Built** (new-device-journey, 2026-12-09, `docs/decisions.md` "A new device's journey"): where this
design and the code differ, the code and `decisions.md` win.

Written as a design only, no code. A user-experience spec on top of `new-device-keys` step 1 (branch
`new-device-keys` at `e31ab3f52`, `docs/research/new-device-keys.md`, its after sheets in
`build/new-device-keys-proof/after/sheets/`). Code read at origin/dev `0e2eb38bb`. Also read:
`docs/messages-auth.md` (§5, §7), `docs/messages-api.md` (§4 to §4C), `docs/messages-protocol.md`
(§4 to §6, §9A to §9C), `docs/ui-motion.md`, `docs/ui-reference.md`, `docs/state-rules.md`, the
privacy policy and terms, and the decisions "Account data follows the account" (2026-12-05) and
"Messages: key changes, hold only verified friends" (2026-12-06).

## 0. Decided by the owner (2026-12-09)

His question, shown Start Fresh: "but we don't have an encrypted backup of the messages? Can't we
somehow have them auth and that's it?" His ruling after the options were laid out:

- **Recovery paths are exactly three.** (1) iCloud Keychain, automatic. (2) Scan a QR code from
  another signed-in device (approved earlier the same day). (3) Start Fresh, the accepted last
  resort, as built: the ask after 10 s, a filled button, a confirmation, no waiting period.
- **Never:** passkey-based recovery, a recovery code, a PIN, a key the server holds.
- "Keep it simple; do design the path of recovering on an account like I experienced, smooth and
  straightforward; think of the users and what they expect and cover every path they might take
  to make sense without being wordy. Keep it all elegant and smooth."

What he experienced: he signed in with the App Review account (email and code) on his Duo, whose
Apple Account differs from the phone that made the account. Messages said it was "still setting
up on this phone", looked stuck for a minute, and the way out was buried. Step 1 fixed the worst
of it; this spec designs the whole journey around it.

### Decided on this design (owner, 2026-12-09, second ruling)

1. **Use Another Device shows only when a scan can work** (`can_join` = `ready`, or `update`
   with the line to update the other device); otherwise Start Fresh is the main button.
2. **One short email to the account's address on every Start Fresh**: text only, no link that
   asks for a sign-in, only when the account has an email address, counted against the email
   budget. Text in §0.2.
3. **Read Receipts keep the normal default after Start Fresh.** The "Off after Start Fresh" item
   is withdrawn (§5 and §8.1 below are superseded on this point).
4. **1.0 waits for all pending work, tested on TestFlight.** The scan is no longer "after 1.0":
   the whole journey is built now, on branch `new-device-journey` (server step 1b, the scan,
   the polish items).
5. **Strings are cut** (design lead): each screen one short title and at most one short
   sentence. §0.1 is the set to build; where it differs from the sketches below, §0.1 wins.

### 0.1 Every string, tightened (build these)

| Screen | Title | Line (at most one) | Buttons |
|---|---|---|---|
| Card, setting up | Setting up Messages | — | — |
| Card, looking | Looking for your messages | They arrive on their own with iCloud Keychain. | Use Another Device (when a scan can work), Start Fresh |
| Card, offline | (the state's title) | You're offline. | (dimmed) |
| Card, server unreachable | (the state's title) | Can't reach Plain. | (dimmed) |
| Card, too many devices | Messages is on too many devices | Sign out on one you don't use. | Try Again, Start Fresh |
| Card, Start Fresh refused by the daily limit | (the state's title) | Too many tries. Try again tomorrow. | (as before) |
| Messages list row, not ready | the card's title | — | opens the card |
| New device, the code | Scan This Code | On your other device, open Messages and tap Scan Code. | Cancel |
| New device, the code, no device can scan yet | Scan This Code | Update Plain on your other device, then tap Scan Code there. | Cancel |
| New device, after the scan | Bringing your messages | — | — |
| New device, the scan did not work | Scan This Code | That didn't work. Scan again. | Cancel |
| New device, too many codes | Scan This Code | Too many codes. Try again later. | Cancel |
| Old device, the row while a code is live | Scan Code for New iPhone (iPad) | — | opens the scanner |
| Old device, after the scan | Let another iPhone in? | Allow only if you're holding it. | Allow, Cancel |
| Old device, sending | Sending to your iPhone | — | — |
| Old device, done | Your iPhone is set up. | — | — |
| Old device, not finished | Your iPhone couldn't finish. | — | OK |
| Old device, refusals (one each, with OK) | This code is for another account. / This code has expired. / This code was already used. / Messages is on too many devices. / Finish setting up Messages here first. / Sign in to Messages first. / You're offline. / Couldn't send. Try again. | — | OK |
| Start Fresh confirmation | Start fresh on this iPhone? | Earlier messages stay on your other devices, which are signed out. Friends see a new key. | Start Fresh (destructive), Cancel |
| The device that was signed out | Messages started fresh on another device. | — | Sign In Again |
| Empty chat after Start Fresh | — | Earlier messages aren't on this iPhone. | — |
| Sign Out on a device let in by a scan | Sign out of Messages? | Messages and the key on this iPhone are deleted. | Sign Out (destructive), Cancel |
| Share sheet, not ready | — | Finish setting up Messages in Plain. | — |
| Site Comments, not ready | — | — | Finish Setting Up to Comment (as built) |

"iPhone" is "iPad" on an iPad (and in the old device's lines, the new device's kind from its
code). What the cuts drop, and why it is still honest:

- **The Allow prompt no longer shows when and how the new device signed in.** The defense was
  never that line: it is that the code must be in front of the person's own camera, scanned
  inside Plain, and Allow is behind Face ID. "Allow only if you're holding it" carries that.
  The server still binds the code to its sign-in (`commit`), and `GET /v1/account/joins/{id}`
  no longer needs `method` or `signed_in_at`.
- **The Start Fresh confirmation no longer names settings and verified marks.** It names the two
  things a person would be surprised by (earlier messages are not here; the other devices are
  signed out) and what friends see. Settings and verified marks are listed in this doc's §5 and
  the decision entry.
- **"They arrive on their own with iCloud Keychain."** implies the same Apple Account (iCloud
  Keychain only reaches it). A person on another Apple Account sees Use Another Device as the
  main way in when a scan can work.

### 0.2 The Start Fresh email (for the lead)

Sent only when the account has an email address; counted against the daily send budget; a send
failure never fails the Start Fresh. Text only (plus the same paper-and-ink HTML dress as the
code email, with no button and no link):

- Subject: **Messages started fresh on a new device**
- Body:

  > Messages for @abe started fresh on a new device on December 9, 2026 at 14:05 UTC. Your other
  > devices were signed out of Messages.
  >
  > If this wasn't you, secure this email account first, then open Plain and sign in again.
  >
  > Plain

  The footer names Plain without its domain: mail apps turn a bare domain into a link, and this
  notice carries none (protocol review, 2026-12-09).

### Why the rejected options are out

- **Sign-in alone, or a key the server holds:** a sign-in proves who you are to the server, and
  anything the server can check it can also reproduce. A key opened by sign-in alone is a key the
  server can open: encryption at rest (Telegram's cloud chats), not end-to-end. The privacy
  policy's "Plain's server cannot" would become false.
- **PIN:** safe only behind hardware that counts guesses (Signal's enclaves; WhatsApp's,
  Messenger's and Apple's HSMs, about 10 tries). On Plain's server the operator could try every
  6-digit PIN in minutes. OPAQUE (RFC 9807) itself says a corrupted server "can run an exhaustive
  offline dictionary attack".
- **Recovery code:** honest on any server, but a code to keep is the ceremony the owner wants gone.
- **Passkey PRF:** honest and one Face ID (WhatsApp ships it for backups since Oct 2025), but a
  second concept beside Apple and email sign-in, which the owner removed on 2026-12-05 as
  confusing. The researched API facts are in §11.

## 1. What a new device lacks

Everything about the account is on the server already: the handle, friends, groups and blocks in
the clear, and the message history (64 MiB), the settings record and the profile, sealed under
keys derived from the **account key** (protocol §9A to §9C). A new device lacks only that key's
32-byte seed. It travels by iCloud Keychain (same Apple Account) or, from step 2, by a scan from a
device that has it. Without either, Start Fresh makes a new key: friends, groups and blocks come
back; the sealed history, settings and profile stay unreadable.

## 2. The card: words, buttons, motion

One card, the same on the Passport, on an empty Messages list (in full, as new-device-keys §3.2),
in the intro's Messages step, and by a button from Site Comments. A Messages list that has chats
shows a row instead, whose glyph and title are the card's current ones; a tap opens the card.

| State | Glyph | Title | Line | Buttons |
|---|---|---|---|---|
| Setting up (first 10 s, or a device with the key enrolling) | spinner | Setting up Messages | none | none |
| Looking, the account can be joined (step 2) | spinner | Looking for your messages | With iCloud Keychain on, they arrive by themselves from your devices on this Apple Account. | **Use Another Device** (filled), Start Fresh (plain) |
| Looking, it cannot (no device left signed in, a review account, or before step 2) | spinner | Looking for your messages | the same | **Start Fresh** (filled) |
| Offline | `offline` | the state's title | You're offline. | the state's buttons, dimmed, none active; it resumes by itself (the one still wait without an active button: the network, not Plain) |
| Server unreachable | spinner | the state's title | Can't reach Plain. Trying again. | the state's buttons, dimmed |
| Too many devices | `notSent` | Messages is on too many devices | Sign out of Messages on a device you don't use, then try again. | **Try Again** (filled), Start Fresh (plain: it makes a one-device list, so it is never blocked by the cap) |
| Ready | `checked`, then the card folds away | — | — | — |

Rules:

- **Nothing still without an action**, except offline, which says so and resumes by itself.
- **One filled button**; the other choice is plain text under it.
- **The line is the only body.** It gives the one fact that decides what to do: messages on a
  device with this Apple Account and iCloud Keychain on arrive by themselves; otherwise the button
  is for them. Was "They arrive on their own from a device that shares your iCloud Keychain."
  (true, but a person on another Apple Account could not tell it did not apply to them).
- **Use Another Device only when a join can work.** The server answers `can_join` with the
  account status an unbound session already reads (§4.5). `ready`: a device of the account that
  is not signed out can scan (dormant counts: an idle phone in a drawer still holds the key).
  `update`: such devices exist, but none runs a build that can scan; the button shows, and the QR
  screen's line becomes "Update Plain on your other device, then open Messages and tap Scan
  Code." (the updated device finds the live code by itself, §4.1). `none`: no device left, or a
  review account; the button is not offered. An older server sends no field: not offered.
- **While the card shows, the phone keeps looking** in iCloud Keychain every 2 s, on every screen
  of this flow (the QR screen too). The key arriving ends any join in progress and goes to Ready.

Motion (`docs/ui-motion.md` tokens only):

- State to state in the same card: title and line crossfade in place (`stepFadeOut`, then
  `Motion.crossfadeDuration`); a button arriving or leaving, `Motion.reveal`; the card's height
  follows on `Motion.content`. Nothing slides: the place does not change.
- The spinner is the system activity indicator (a wait with no known end).
- Ready: the spinner becomes `checked` (`.replace`, `Motion.quick`), `success` haptic, then the
  card folds on `Motion.content` while the list's chats crossfade in. One change, never a pop.
- Reduce Motion: every move is the 0.2 s crossfade (`Motion.animate(_:crossfading:)`); the
  spinner rests as a still `looking` glyph; the haptic stays.
- VoiceOver: title and line are one element ("Looking for your messages. With iCloud Keychain
  on, they arrive by themselves from your devices on this Apple Account."); the buttons are
  sibling elements after it. A state change posts `.layoutChanged` on the card; Ready announces
  "Messages is ready."

## 3. The journey map

"Card" is §2's card. "Return": what shows when the person leaves Plain and comes back.

| # | Arrival | What they see, in order | Action | Return |
|---|---|---|---|---|
| J1 | **New account** (Apple or email) | handle, name, then Messages ready (`celebrate` once: the Passport printed) | none | ready |
| J2 | **Same Apple Account, new phone**, iCloud Keychain on | "Setting up Messages", usually under 2 s; then the list, its chats filling as the history arrives (crossfade, no pop) | none | ready |
| J3 | **Same Apple Account, key slow** | "Setting up Messages" 10 s, then the card; it keeps looking and finishes by itself | wait (the line says so) | the card at once (`keyAsked`), still looking |
| J4 | **Same Apple Account, iCloud Keychain off** | as J3; the key never comes; the line names the cause | Use Another Device, or Start Fresh | the card |
| J5 | **Another Apple Account, the old device at hand** (the owner's case) | the card, **Use Another Device**; the QR screen; on the old device, the row "Scan Code for New iPhone" is already on top of its Messages list; scan, Allow; the new phone: "Bringing your messages", then ready | 3 taps and a scan (§4) | the card; the QR screen closes when Plain leaves the front (its join is cancelled) |
| J6 | **Another Apple Account, the old device exists but is not here** | the card; the person leaves it. Browsing, tabs, favorites and reading Site Comments are untouched | come back with the device: the same card, the same choice | the card, while the sign-in lives (24 h unbound, auth §7.2), then "Sign in again", then the card |
| J7 | **No other device left** | the card with **Start Fresh** filled | Start Fresh, confirm (§5) | — |
| J8 | **Reinstall on the same phone** | Keychain items outlive the app, and Plain keeps the account key on a fresh install (`FreshInstallSecrets` drops only the session), so J2 even with iCloud Keychain off; a key that came by a scan stays too (§7.3). A phone that was erased or replaced: J4, J5 or J7 | as J2 | — |
| J9 | **Signed out, then in again** | Sign Out keeps the synced key (protocol §4 rule 4): J2 with no wait. A phone let in by a scan forgets its copy at Sign Out (a borrowed phone keeps nothing), after §7.3's question | none, or one scan | — |
| J10 | **Two phones on two Apple Accounts, used in turn** | before step 2: each Start Fresh signs the other out (§6). From step 2: one scan, both stay in | one scan | both ready |
| J11 | **The key arrives while the confirmation is up** | the confirmation closes by itself and the card goes to Ready (the engine still refuses a late Start Fresh, new-device-keys §4.3) | — | ready |
| J12 | **The replaced key reappears in iCloud Keychain after Start Fresh** | nothing; the device that replaced it rewrites the synced slot with the current key, only if the stray one is exactly the key it replaced (§7.3) | none | ready |
| J13 | **Offline during setup** | the card's line "You're offline."; resumes by itself | none | the card |
| J14 | **Server down** | "Can't reach Plain. Trying again.", retried every 10 s in front (`messagesEnrollRetryDelay`) | none | the card |
| J15 | **Banned account** | the Passport's banned notice (as built); no card | as built | — |
| J16 | **Account deleted elsewhere** | the sign-in offer with "Your account was deleted from another device." (as built) | sign in to make a new one | — |
| J17 | **App Review**, a reviewer's fresh phone, review address and fixed code | 10 s, the card with **Start Fresh** filled (never Use Another Device: `can_join` is `none`), confirm, ready; Plain Team says hello to the new key within seconds | Start Fresh | ready |
| J18 | **iPad** | the same journeys; "iPhone" becomes "iPad" from `UIDevice.current.userInterfaceIdiom`; on the other device, the new device's kind comes from the code | as on iPhone | as on iPhone |
| J19 | **Share sheet**, Messages not ready | the Messages part shows one line, "Finish setting up Messages in Plain.", no friends; Read Later and Add to Favorites work | none in the sheet (an extension cannot open its app); the next Plain launch shows the card | — |
| J20 | **Site Comments**, Messages not ready | reading works; the composer is **Finish Setting Up to Comment** (as built), opening the Passport's card. From step 1b a phone still setting up may comment and the button goes | Finish Setting Up | — |
| J21 | **A device after another one started fresh** | §6's notice | Sign In Again | the notice |

## 4. Use Another Device (step 2)

### 4.1 Who shows, who scans, and how the old device finds it

The new device shows a code; the old device scans it, as in WhatsApp's and Signal's transfers.
The code is plain data, **not a link**: a custom scheme can be claimed by any app and iOS does not
define which one opens it (Apple, "Defining a custom URL scheme"), and a link could be sent or
tapped without any scan. Only Plain's scanner reads it.

The old device needs nothing to find: **when the new device shows its code, every signed-in
device of the account gets a row on top of its Messages list and on its Passport, "Scan Code for
New iPhone"**, live for as long as the code is: it arrives by the event stream (`join`, with `expires_in_s`, a
relative time so a wrong clock cannot hide it), goes with `join_ended` (`cancelled`, `replaced`,
`sent`, `used` or `failed`) or when its time is up, and a device that
opens Plain later reads `GET /v1/account/joins/live`. A tap opens the scanner. Add Friends'
Scan a Code reads the code too. The row only opens a camera: a stranger who triggers it gains
nothing without a code in front of that camera and an Allow.

### 4.2 Screens

New device, Use Another Device:

```
  Cancel                                        (nav)

               Scan This Code
       [              QR              ]
   On another device signed in as @abe, open
   Messages in Plain and tap Scan Code.
```

- One line: where to go, and which account. It matches the old device's row word for word.
- The code and its join live 10 minutes. At 9.5 minutes a new one is registered and crossfades in
  (`Motion.crossfadeDuration`); the old join stays valid, and polled, until its own 10 minutes
  end, so a scan made just before the swap still lands. Cancel and leaving Plain delete the
  session's joins; the card returns with Start Fresh under it. While the code shows, Auto-Lock is
  held off (`isIdleTimerDisabled`, restored when the screen goes), so the phone does not lock while
  the person fetches the other device. Once the blob is read, leaving Plain no longer cancels:
  enrollment finishes on the next return.
- States: offline (the code dims, "You're offline."; it comes back with the network); server
  error ("Can't reach Plain. Trying again."); the sign-in older than 24 h ("Sign in again", then
  the card); too many codes ("Too many codes. Try again in N min.", N from the server's `retry_after_s`;
  it clears by itself when the time is up).
- Allowed: the code crossfades to a spinner and "Bringing your messages", then the card's Ready.
  A failed enrollment after the key is stored (network, server) retries by itself; the key is
  already here. A blob that does not open or verify: back to the code screen with a new code and
  "That didn't work. Scan again." (`join_ended` `failed` tells the old device). At the device cap:
  the card's too-many state.
- VoiceOver: "Code for your other device. On another device signed in as @abe, open Messages in
  Plain and tap Scan Code." Reduce Motion: the code changes by crossfade only.

Old device, after the scan:

```
   Let Another iPhone In?
   It signed in with your email 2 min ago.
   It will be able to read your messages. Allow
   only if you're holding it.

   [ Allow ]          (Face ID or the passcode)
     Cancel
```

- "Another iPhone" / "Another iPad" from the code's device kind. The sign-in line comes from the
  server and says "with your email" or "with Apple", and the time. It is context for the person,
  not proof: what protects them is that they scan in their own hands and tap Allow.
- Allow asks for Face ID, Touch ID or the passcode (`LAContext`, `.deviceOwnerAuthentication`).
  On a device with no passcode the Allow tap itself is the confirmation: that device already
  gives its key to anyone who holds it unlocked.
- After Allow: the sheet shows a spinner and "Sending to your iPhone" until the account's list
  holds the scanned `Dn` (the stream's `device_list` event, with a read every 10 s in case the
  stream drops), then `checked`, `success` haptic, "Your iPhone is set up.", and closes itself
  after 1 s. On any other `join_ended` (`failed`, `cancelled`): "Your iPhone couldn't finish. Check
  it." with OK, at once. After 2
  minutes with neither: "Your iPhone didn't finish yet. Check it." with OK.
- Refusals, one line each, with OK: "This code is for another account." / "This code has
  expired. Scan the new one." / "Messages is on too many devices. Sign out of Messages on a
  device you don't use, then try again." / "Finish setting up Messages on this iPhone first." (the
  scanner is set up but its own key is missing) / "Sign in to Messages first." (signed out: the
  code names no handle) / "This code was already used." / "This code doesn't match. Scan it
  again." (commit mismatch) / "You're offline." / "Couldn't send. Try again." (server error or
  rate limit).
- VoiceOver reads the title, both lines, then the buttons.

### 4.3 What people coming from other apps expect

| App | New device with the old one at hand | Steps |
|---|---|---|
| WhatsApp (iPhone to iPhone, since 2023) | new phone registers and shows a QR code; old phone: Settings, Chats, Transfer Chats to iPhone, Start, scan | ~5 |
| Signal (iOS transfer, 2020) | new phone verifies the number, "Transfer from iOS Device", shows a QR; old phone confirms and scans; old phone's Signal is cleared | ~5 |
| Instagram (end-to-end encrypted chats) | the PIN, or "a one-time code on another device", or automatic from a key in iCloud Drive on the same Apple Account | 2 to 4 |
| iMessage | same Apple Account: sync by itself; nothing for another account | 0 |
| Telegram | sign in, everything there (cloud chats are not end-to-end) | 0 |
| **Plain** | same Apple Account: 0. Otherwise: Use Another Device; on the old device the row is waiting: tap it, scan, Allow | 4 |

How the design meets each: an iMessage or Telegram user ("I signed in, where are my
messages?") reads "Looking for your messages" and, if on the same Apple Account, gets them; the
line names the condition without a lecture. A WhatsApp or Signal user recognizes "scan from your
old phone" and "start without history" (Signal's "skip transfer"). An Instagram user finds no PIN
to forget.

### 4.4 Protocol outline

From new-device-keys §3.4, settled here. `label(x)` is the protocol's domain label (§3).

1. **New device** (unbound session of the account) makes `join_id` (16 random bytes), a 32-byte
   secret `S`, an X25519 key pair `En`, and its device key `Dn` (Ed25519). It registers:
   `POST /v1/account/joins {join_id, kind, commit}`, `kind` one byte, `1` iPhone, `2` iPad (the
   same byte in the code and the commit), `commit` =
   SHA-256(`label("plain.devicejoin.commit.v1")` ‖ `join_id` ‖ `En.pub` ‖ `Dn.pub` ‖ `kind`). A
   session holds at most 2 live joins (the current code and the one it just replaced).
2. **The code**: the text `plainjoin1:` then unpadded base64url of `account_id` (16) ‖ `join_id`
   (16) ‖ `S` (32) ‖ `En.pub` (32) ‖ `Dn.pub` (32) ‖ `kind` (1). The prefix lets Plain's scanner
   tell it from a friend's code. `S` and `En` travel only through the camera.
3. **Old device** (bound, holding the current account key): refuses another account; reads
   `GET /v1/account/joins/{join_id}` (`kind`, `commit`, sign-in `method` and time); recomputes the
   commit from the code and refuses a mismatch, so the screen's description belongs to this code;
   reads the server's live `at_cap` from the same answer and refuses only when it is true.
   `at_cap` uses ordinary enrollment's rule (protocol §5: signed-out entries are dropped and the
   oldest dormant one is evicted), so it is true only when enrollment could not make room; asks; after Allow seals with **HPKE PSK mode** (RFC 9180; CryptoKit
   `HPKE.Sender(recipientKey:ciphersuite:info:presharedKey:presharedKeyIdentifier:)`), suite
   `Curve25519_SHA256_ChachaPoly` (DHKEM X25519 HKDF-SHA256, HKDF-SHA256, ChaCha20-Poly1305),
   `psk` = `S`, `psk_id` = `label("plain.devicejoin.psk.v1")`, `info` =
   `label("plain.devicejoin.v1")` ‖ `account_id` ‖ `join_id` ‖ `Dn.pub` ‖ `En.pub`, empty AAD. The
   plaintext is the seed (32) ‖ the old device's accepted list `version` (8, big-endian) ‖ its
   `list_hash` (32). It writes `PUT /v1/account/joins/{join_id} {enc, blob}` once.
4. **New device** polls `GET /v1/account/joins/mine/blob` every 2 s while the code shows (one
   request covers both of its live joins). The
   read does not consume the row: it stays readable by the registering session until that session
   enrolls, sends `DELETE`, or the 10 minutes end, so a lost answer is read again. The device
   opens the blob, checks that the seed's public key signs the server's head list **and** that the
   head is at or after the checkpoint and chains to it (`GET …/devices/history`), so a server
   replaying an older list is refused (an unbound session may read its account's list history
   already, auth §7.2). It stores the seed **device-only**, marked `joined` (§7.3), then enrolls
   with `POST /v1/devices`; enrolling deletes that session's joins (`join_ended` `used`), not
   another session's.
5. **History stays with its key.** A device seeds the history log (`history_seed`) only under a
   key it made itself or got from its own iCloud Keychain (provenance `synced`, §7.3): the same
   person, by the same Apple Account. Under a `joined` key it keeps its local messages for itself
   and uploads none, so a device that lets another in never hands it what an earlier key
   protected, and the device that was let in never pushes its old store to the device that let it
   in. Builds before step 2 cannot hold a joined key, so they never break this.
6. **Fixtures:** the code bytes, `commit`, the HPKE `info` and a sealed blob for fixed inputs go in
   the protocol fixtures, for the Swift tests and the future Android app.

What each party can do:

| Who | Can | Cannot |
|---|---|---|
| The server, malicious or breached | see that a join happened and when; withhold the blob; make the "Scan Code" row appear | open the blob (no `En` private key, no `S`); forge one the new device accepts (no `S`); pass off an old list (checkpoint); add a device without the account key's signature |
| Someone who photographs the code | nothing: the blob is sealed to `En`, whose private half never leaves the new device | finish the join |
| Someone with only the email inbox | sign in, show their own code, make the row appear on the owner's devices; get the key **only if** the owner scans that code with their own device and taps Allow past "It signed in with your email 2 min ago" and "Allow only if you're holding it" | trigger an Allow remotely: there is no link, no push, no remote Approve; the code must be in front of the owner's camera |
| Another app on either phone | nothing: the code is not a link and is read only by Plain's scanner | intercept `S` or `En` |

### 4.5 Server pieces (step 2)

- **Migration** `00NN_device_joins.sql`, the next free number when it lands. Today dev's last is
  `0029_accept_proof.sql`; branch `report-alerts` holds `0030_report_alerts.sql`; expect 0031.
  Shipped migrations are never edited. `device_joins`: `join_id` (pk), `account_id`, `session_id`
  (at most 2 live per session, checked in the insert), `kind` (1 or 2, checked), `commit` (32 bytes),
  `method`, `signed_in_at`, `enc`, `blob` (≤ 512 bytes), `expires_at` (now + 10 min). Every read
  checks `expires_at`; a job deletes expired rows every minute; enrollment deletes the enrolling
  session's rows; account deletion and `identity/replace` delete the account's rows.
- **Routes:**
  - `POST /v1/account/joins` `{join_id, kind, commit}`: unbound session with a handle; with 2
    live for the session, the older is deleted first; 201. 403 `join_unavailable` for review
    accounts. Sends `join {join_id, kind, expires_in_s}` to the account's streams.
  - `DELETE /v1/account/joins/{join_id}?reason=cancelled|failed` (a query parameter: a `DELETE`
    body has no defined meaning): the registering session; 204. Every deletion other than expiry
    sends `join_ended {join_id, reason}`.
  - `GET /v1/account/joins/{join_id}`: a bound session of the account; `{kind, commit, method,
    signed_in_at, at_cap}`; one 404 `not_found` for expired, used or another account.
  - `GET /v1/account/joins/live`: a bound session; the live joins not yet written, with
    `expires_in_s`, for a device that opens Plain after the event.
  - `PUT /v1/account/joins/{join_id}` `{enc, blob}`: a bound session in the account's current
    list, the join of the same account and not expired; once (409 `join_used`). Sends
    `join_ended {join_id, sent}`, so the other devices' rows go.
  - `GET /v1/account/joins/mine/blob`: the registering session; 204 until one of its joins is
    written, then 200 `{join_id, enc, blob}` until it ends.
  - `can_join` (`none`, `update` or `ready`) joins the account status an unbound session reads
    (auth §7.2 "Account"): `ready` when a device not signed out reports `joins`, `update` when
    such devices exist but none reports it, `none` otherwise and for review accounts.
  - **Capability:** `devices.supports_joins` (boolean, default false, in the same migration), set
    from `"joins": true` in the enrollment body and in the bound status read each launch sends.
- **Auth:** `POST`, `DELETE` and `GET …/blob` join auth §7.2's list of what an unbound session may
  call; the rest need a bound session.
- **Limits:** 20 joins an hour per account; blob polls 40 a minute per session (one poll every 2 s covers both joins); scans' `GET` 60 an
  hour per account; `PUT` 10 an hour per account.
- **Old builds keep working:** they never call these routes, ignore the `join` event and
  `can_join`, and see a joined device as any new device of the account. A new app on an older
  server gets no `can_join` and does not offer the button.
- **Privacy policy**, both copies (`docs/privacy.md`, `server/internal/web/privacy.md`), the
  "your account's copies" bullet gains: "When you let another of your devices into Messages, a
  sealed copy of your key passes through our server for up to 10 minutes. We cannot open it."

## 5. Start Fresh, and the first minutes after

Confirmation (replaces new-device-keys §3.3's line; the loss is the account's, not only this
phone's, so it says so):

- Title: **Start fresh on this iPhone?**
- Line: **Earlier messages stay only on devices that already have them. Your other devices will
  be signed out, friends will see a new key, and your Messages settings and verified friends
  reset.**
- Buttons: **Start Fresh** (destructive), **Cancel**.

Re-authentication: a sign-in under 5 minutes old covers it. Later, Start Fresh from the list or
Site Comments opens the Passport's card with the confirmation, and the Passport asks for the
email code or Apple's sheet first, then replaces. The intro runs the same re-authentication in
place (the code alert or Apple's sheet over the intro), then replaces and goes on. No route ends in "Try
again" without the way to do it.

The first minutes after:

| Thing | What the person sees |
|---|---|
| Friends, groups, blocks | the list fills at once from the server, every chat there, no previews |
| A chat they open | empty, with one centered line at the top, once: **Earlier messages aren't on this iPhone.** It answers "where are my messages?" where it is asked |
| Name and photo | asked once (the existing sheet), prefilled with the name Apple sent, if any |
| Read Receipts | the choice this device already knew; on a device that never knew it, **Off** until the person turns it on (sending nothing they did not choose; the decision "Account data follows the account", M18, already holds receipts Off until the choice is read) |
| Pins, unread marks | none |
| Verified marks they gave | none: re-verify with Check Code (the line named it) |
| Their friends | unverified: the quiet row "Abe's key changed." with Check Code; verified: the Accept card, holding until they accept |
| New messages | flow at once with friends who did not verify; with a verified friend after the Accept |
| Their other devices | §6 |

## 6. The device that was signed out

The notice (replaces "Messages was set up on another device. Sign in again to use it here."):

```
  Messages started fresh on another device
  Your messages here stay on this iPhone.
  [ Sign In Again ]
```

- The line answers the first fear. It is true: the device keeps its local messages, and under
  §4.4 rule 5 they stay its own, readable here, never uploaded under the new key.
- Signing in again there: before step 2, the card with Start Fresh, which signs the other phone
  out in turn (J10). **Acceptable until step 2**: rare (two Apple Accounts on one person's two
  phones, both in daily use), and every step says what it does before it happens. From step 2
  the card offers Use Another Device: one scan and both stay in.

## 7. Limits, abuse, key slots

### 7.1 Server limits (step 1b)

- `identity/replace` (Start Fresh): **3 a day per account**, counted after the re-authentication;
  the 4th answers 429 `rate_limited`, shown as "Too many tries. Try again tomorrow." under the
  button. **Review accounts are exempt** (several reviewers and devices in a day; their sign-in is
  already guarded by the fixed code's own budget).
- A replacement **ends every other session of the account**, bound and unbound.
- Comments accept an unbound session of an account with a handle (new-device-keys §3.5).

### 7.2 Someone with only the email inbox

They can sign in and Start Fresh. Then: friends who never verified send new messages to them with
a quiet "Abe's key changed."; verified friends hold; the person's devices are signed out with §6's
notice. They **cannot read any earlier message**: the history is sealed under the old key, the old
devices keep their copies, and §4.4 rule 5 stops those copies flowing to the new key. Owner's
ruling: no waiting period.

Is the notice enough? On the person's devices it is loud: they are signed out, and §6 says why.
The remedy is the same whoever did it (sign in again, which needs the inbox too, so secure the
email). Recommended (§10): one plain email to the account's address on every Start Fresh, in step
1b: "Messages started fresh on a new device." It reaches the inbox's owner even when an attacker
reads it too. Sign in with Apple accounts have no address and are guarded by Apple's sign-in.

### 7.3 Key slots (step 2; J8, J9, J12)

The account key can live in the synced slot and in one device-only record, which carries its
provenance (`made` or `joined`):

- **Synced** (today): the iCloud Keychain item. Written only by a device that made the key
  (sign-up, Start Fresh) or got it from that same slot.
- **Made here** (new): a device that makes a key by Start Fresh also keeps it in the device-only
  record, marked `made`, with the public key of the key it replaced (this replaces any `joined`
  record).
- **Device-only** (new): `account-key-local.<account id>`, marked `joined`. Written only by a join.
  **A joined key is never written to the synced slot**, under any condition. Like the synced key,
  it outlives a reinstall (Keychain items outlive the app, and `FreshInstallSecrets` drops only
  the session), so deleting Plain never destroys it silently.

Reads prefer the slot whose key signs the server's head list. A synced key that does not sign it
is ignored, except one case: when the synced slot holds exactly the key a `made` record replaced (a late
iCloud copy) and the `made` key still signs the server's head list, the device writes it back to
the synced slot (J12). Nothing else is ever overwritten.

Sign Out keeps the synced key (today) and deletes the joined one, so a borrowed phone keeps
nothing. Because the server cannot know whether another usable copy exists (a lost phone still
looks signed in), Sign Out on a device holding a joined key always asks first: **"Sign out of
Messages?"**, line **"Messages on this iPhone are deleted, and it forgets the key to your
messages. Signing in again here needs your other device."**, plus, when the store holds messages
from before the join (§4.4 rule 5: kept only here), **"Earlier messages only on this iPhone can't
come back."**; Sign Out (destructive) and Cancel. It keeps the existing sign-out line's first
sentence ("Messages on this iPhone are deleted."). Delete Account and a replacement
elsewhere delete the device-only record, whatever its provenance.

## 8. Build plan

### 8.1 Safe for 1.0 (copy and polish on step 1; app only; small)

| Item | Change | Risk |
|---|---|---|
| a | The card's line: "With iCloud Keychain on, they arrive by themselves from your devices on this Apple Account." | string |
| b | The confirmation's line (§5) | string |
| c | The signed-out device's notice (§6): title, line, Sign In Again | string |
| d | Offline and server-down lines in the card, buttons dimmed (§2), if step 1 lacks them | small |
| e | Too many devices: Start Fresh as the plain second button (§2), so it is never a dead end | small |
| f | Start Fresh from the list, intro or comments goes through the Passport's re-authentication (§5), if step 1 still shows "Couldn't set up Messages. Try again." there | small |
| g | The list row mirrors the card's glyph and title; an empty list shows the full card (§2) | small |
| h | The share sheet's line when not ready (J19) | small, extension |
| i | Read Receipts Off after a Start Fresh on a device that never knew the choice (§5) | small engine change; privacy |

Not for 1.0: the empty chat's line (§5; the engine must know a chat predates the key), and all of
step 2.

### 8.2 Later steps

| Step | What | Size |
|---|---|---|
| 1b | Server: replacement limit (review exempt), end every other session on replacement, comments with an unbound session, the email on Start Fresh; app: comment while setting up | ~300 lines Go + tests, ~100 Swift |
| 2 | Use Another Device: migration, routes, `can_join`, the `join` event and row, scanner path, HPKE seal with checkpoint, key slots and provenance, `history_seed` rule, Sign Out warning, the empty chat's line, policy sentence | ~500 Go + tests, ~1,100 Swift + tests, one UI pass (matrix, frame strips) |
| 3 | The device picker for a full account (protocol §5), so a scan can free a slot | small |

Step 2 can be the first update after 1.0.

## 9. Every screen, sketched

```
CARD · setting up                CARD · looking, can join         CARD · looking, cannot
[spin] Setting up Messages       [spin] Looking for your messages [spin] Looking for your messages
                                 With iCloud Keychain on, they    With iCloud Keychain on, they
                                 arrive by themselves from your   arrive by themselves from your
                                 devices on this Apple Account.   devices on this Apple Account.
                                 [ Use Another Device ]           [ Start Fresh ]
                                   Start Fresh

CARD · offline                   CARD · too many devices          LIST ROW (mirrors the card)
[wifi.slash] Looking for your    [!] Messages is on too many      [spin] Looking for your
messages                         devices                          messages                    >
You're offline.                  Sign out of Messages on a
[ Start Fresh ] (dimmed)         device you don't use, then try
                                 again.
                                 [ Try Again ]
                                   Start Fresh

INTRO · Messages step            QR (new device)                  ROW (old device, while live)
[spin] Looking for your messages Cancel                           [qrcode.viewfinder] Scan Code
With iCloud Keychain on, …            Scan This Code              for New iPhone            >
[ Use Another Device ]           [          QR          ]
  Start Fresh                    On another device signed in as
  Continue                       @abe, open Messages in Plain
                                 and tap Scan Code.

ALLOW (old device)               ALLOW · sending                  CONFIRM START FRESH
Let Another iPhone In?           [spin] Sending to your iPhone    Start fresh on this iPhone?
It signed in with your email     → [check] Your iPhone is set up. Earlier messages stay only on
2 min ago.                                                        devices that already have them.
It will be able to read your                                      Your other devices will be signed
messages. Allow only if you're                                    out, friends will see a new key,
holding it.  [ Allow ]                                            and your Messages settings and
  Cancel                                                          verified friends reset.
                                                                  [ Start Fresh ] (destructive)
                                                                    Cancel

QR · allowed (new device)        SIGNED-OUT DEVICE                EMPTY CHAT AFTER START FRESH
[spin] Bringing your messages    Messages started fresh on        Earlier messages aren't on
                                 another device                   this iPhone.
                                 Your messages here stay on
                                 this iPhone.
                                 [ Sign In Again ]

SIGN OUT, a joined key           SITE COMMENTS (not ready)        SHARE SHEET (not ready)
Sign out of Messages?            … comments …                     Finish setting up Messages in
Messages on this iPhone are      [ Finish Setting Up to Comment ] Plain.
deleted, and it forgets the key                                   (Read Later, Add to Favorites)
to your messages. Signing in
again here needs your other
device.
[ Sign Out ] (destructive)
  Cancel
```

## 10. For the owner

1. **Use Another Device filled and Start Fresh plain when a join can work; Start Fresh filled
   when it cannot** (step 2). Recommended: yes. The server knows, so the screen never offers a scan
   that cannot work, and a reviewer never sees it.
2. **The old device finds the scanner by itself**: a row on its Messages list and Passport while
   the new device shows its code. Recommended: yes; no link (unsafe), no push (no nag).
3. **An email to the account's address on every Start Fresh** (step 1b). Recommended: yes.
4. **Read Receipts Off after a Start Fresh on a device that never knew the choice.** Recommended:
   yes, in 1.0 (item i).
5. **Two phones on two Apple Accounts sign each other out until step 2.** Recommended: accept for
   1.0, with §6's notice.

## 11. Research kept for the record (read 2026-12-09)

Passkey PRF (rejected): `ASAuthorizationPublicKeyCredentialPRFAssertionInput`,
`…PRFRegistrationInput` (`checkForSupport`), `…PRFAssertionOutput` (`first`, `second`), iOS 18.0+;
Apple: the keys "are available anywhere the passkey is available"; hybrid PRF was wrong on iOS
18.0 to 18.3, fixed in 18.4; Google Password Manager passkeys all support PRF; third-party managers
vary (Bitwarden 0 % on iOS Safari in Corbado's Sept 2026 tests).

Sources:
[Apple PRF assertion input](https://developer.apple.com/documentation/authenticationservices/asauthorizationpublickeycredentialprfassertioninput-swift.struct),
[PRF registration output](https://developer.apple.com/documentation/authenticationservices/asauthorizationpublickeycredentialprfregistrationoutput-swift.struct),
[Apple forum 764730, hybrid PRF](https://developer.apple.com/forums/thread/764730),
[Apple: defining a custom URL scheme](https://developer.apple.com/documentation/xcode/defining-a-custom-url-scheme-for-your-app),
[CryptoKit HPKE PSK sender](https://developer.apple.com/documentation/cryptokit/hpke/sender/init(recipientkey:ciphersuite:info:presharedkey:presharedkeyidentifier:)),
[Corbado PRF guide, 2026-09-29](https://www.corbado.com/blog/passkeys-prf-webauthn),
[Signal Secure Value Recovery](https://signal.org/blog/secure-value-recovery/),
[Signal Secure Backups, 2025-09-08](https://signal.org/blog/introducing-secure-backups/),
[Signal iOS device transfer, 2020-06-09](https://signal.org/blog/ios-device-transfer/),
[WhatsApp E2EE backups, 2021](https://engineering.fb.com/2021/09/10/security/whatsapp-e2ee-backups/),
[WhatsApp passkey backups, 2025-10-30](https://blog.whatsapp.com/encrypting-your-whatsapp-chat-backup-just-got-easier),
[WhatsApp QR transfer, MacRumors 2023-05-03](https://www.macrumors.com/2023/05/03/whatsapp-transfer-chats-without-icloud/),
[Instagram: restore end-to-end encrypted messages](https://help.instagram.com/181498768075970),
[Messenger Labyrinth whitepaper, Dec 2023](https://engineering.fb.com/wp-content/uploads/2023/12/theLabyrintHencryptedMessagestorageProtocol_12-6-2023.pdf),
[Apple iCloud Keychain escrow](https://support.apple.com/guide/security/escrow-security-for-icloud-keychain-sec3e341e75d/web),
[Apple iCloud data security](https://support.apple.com/en-us/102651),
[Telegram FAQ](https://telegram.org/faq),
[Matrix key backup](https://spec.matrix.org/latest/client-server-api/),
[OPAQUE, RFC 9807](https://www.rfc-editor.org/rfc/rfc9807.html).

Not confirmed: WhatsApp's exact iPhone menu path (press coverage; its help center did not load);
Instagram's step count (its help page loads only a summary).

## 12. Review

Round 1, in parallel (`build/key-recovery-design-proof/reviews/r1-*.md`). Codex: 11 blocking, 2
minor. Neon: 13 blocking, 6 minor. Taken, all of them except where noted:

- **The code as a `plainbrowser://` link** (both): any app can claim the scheme, iOS picks
  arbitrarily, and a link could raise Allow with no scan. Now plain data, Plain's scanner only;
  the old device gets a live row instead (§4.1).
- **A joined key could reach another Apple Account's iCloud Keychain through the "overwrite"
  rule** (both): provenance; a joined key is never written to the synced slot; the only overwrite
  is the exact key this device replaced (§7.3).
- **Sign Out silently destroys the last copy** (Neon): the warning (§7.3).
- **Reading the blob deleted it before it was stored** (both): readable until enrollment, DELETE or
  expiry; the old device waits for the join to land before saying it worked (§4.2, §4.4).
- **Rotation, cancel and the join cap trapped the user** (both): one live join per session,
  replaced first, deleted on Cancel and on leaving; limits raised; states for every failure (§4.2,
  §4.5).
- **Dormant is not keyless** (both): dormant devices count; `can_join` comes from the server, `none`
  for review accounts (§2, §4.5).
- **Too many devices was a dead end** (Codex): Start Fresh under Try Again (§2); the picker stays
  step 3.
- **A replayed old list** (Codex): the sealed checkpoint (§4.4).
- **The server's sign-in description was not bound to the code** (both): `commit` (§4.4).
- **Start Fresh's line understated the loss; Read Receipts silently On; verified marks dropped**
  (both): the new line names all three; Read Receipts Off when the choice is unknown (§5).
- **History crossing keys** (Codex, via iCloud after an inbox attacker's Start Fresh): partly
  refuted (an inbox attacker cannot place a key in the person's iCloud Keychain); the rule for
  joins is §4.4 rule 5 (narrowed in round 2). Local messages are never deleted by a key change, so
  §6's "Your messages here stay on this iPhone." holds (Neon).
- **The 3-a-day limit breaks App Review** (Neon): review accounts exempt (§7.1).
- **HPKE suite, `psk_id`, encodings** (both): specified, with fixtures (§4.4).
- **No passcode blocks Allow** (Neon): the tap is the confirmation there (§4.2).
- **Start Fresh after 5 minutes outside the Passport** (Neon): routed through the Passport's
  re-authentication (§5, 1.0 item f).
- **Minors taken:** the line's iCloud Keychain condition; reinstall keeps the key (J8); the device
  kind from the code; "Another iPhone"; "with Apple"; `userInterfaceIdiom`; sweep every minute;
  the Keychain search runs on the QR screen; title and line as one VoiceOver element with sibling
  buttons; the intro in §9; the email in step 1b in both places; the list row mirrors the card.

Round 2 (`r2-*.md`). Codex: 4 blocking, 2 minor. Taken:

- **Sign Out could not know it held the last copy** (a lost phone looks signed in): it now always
  asks when it holds a joined key (§7.3).
- **A reinstall dropped the joined key silently**: it now outlives a reinstall, as the synced key
  does (§7.3, J8).
- **`can_join` counted devices on builds that cannot scan**: devices report `joins`; with none
  able, the QR screen says to update Plain there (§2).
- **History isolation would ship after the 1.0 notice**: refuted as a 1.0 problem (before step 2
  a device only seeds under a key it made or got from its own iCloud Keychain, so the same
  person), and the rule is now stated by provenance (§4.4 rule 5): never seed under a joined key.
- **Minors:** "It will be able to read your messages"; "Your iPhone is set up."; the retry delay
  from the server.

Neon round 2 (same revision as Codex's; 8 blocking, 5 minor). Already fixed by Codex's round 2:
capable devices for `can_join`, Sign Out always asks, the joined key outlives a reinstall, the
retry delay. Taken: the Start Fresh key kept device-only (`made`) so a late iCloud copy cannot
lose it (§7.3); joins overlap during the swap and enrollment ends only the enrolling session's
joins (§4.2, §4.5); `join_ended` and `expires_at` so the old device's row never lingers (§4.1);
the device history read is already open to an unbound session (auth §7.2) and `PUT` checks the
account and expiry; the cap from the server (`at_cap`), automatic enrollment retry, the old device
waits for `Dn` with a fallback read and hears `failed`; Auto-Lock held off while the code shows;
old-device error lines; the kind byte, prefix and unpadded encoding; the intro's in-place
re-authentication; the stale confirmation closes on Ready; the offline row's wording. Refuted:
"move the history rule into 1.0" (as Codex's: before step 2 no device can hold a joined key, and
a reseed under a key the same person made only restores their own messages).

Round 3 (`r3-*.md`, the last round allowed). Codex: 2 blocking, both taken: `at_cap` follows
ordinary enrollment's rule (signed-out entries dropped, the oldest dormant evicted), so a join is
refused only when enrollment could not make room (§4.4); Sign Out on a joined device keeps the
existing "Messages on this iPhone are deleted." and adds "Earlier messages only on this iPhone
can't come back." when it holds pre-join messages (§7.3).

Neon round 3: 2 blocking, 4 minor, all taken: one poll covers both live joins, so the swap never
passes the poll limit (§4.4, §4.5); the `joins` capability is stored (`devices.supports_joins`)
and `can_join` is `none`, `update` or `ready` (§2, §4.5); `PUT` sends `join_ended` `sent` and
`/joins/live` lists only unwritten joins; the old device's sheet ends on any non-`used` end; one
device-only record with its provenance, deleted in full, written back only while it signs the
head (§7.3); `reason` as a query parameter; `expires_in_s` instead of a clock time.

No round 4: three rounds is the lane's limit. Round 3's findings were spec details, each fixed;
none changes a screen, a string the person reads, or the security argument.
