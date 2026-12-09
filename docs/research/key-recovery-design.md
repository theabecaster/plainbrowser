# Messages on a new device: the whole journey (2026-12-09, key-recovery-design lane)

Design only, no code. A user-experience spec on top of `new-device-keys` step 1 (branch
`new-device-keys` at `e31ab3f52`, `docs/research/new-device-keys.md`, its after sheets in
`build/new-device-keys-proof/after/sheets/`). Code read at origin/dev `0e2eb38bb`. Also read:
`docs/messages-auth.md`, `docs/messages-api.md`, `docs/messages-protocol.md` §4 to §6 and §9A to
§9C, `docs/ui-motion.md`, `docs/ui-reference.md`, `docs/state-rules.md`, the privacy policy and
terms, and the decisions "Account data follows the account" (2026-12-05) and "Messages: key
changes, hold only verified friends" (2026-12-06).

## 0. Decided by the owner (2026-12-09)

His question, shown Start Fresh: "but we don't have an encrypted backup of the messages? Can't we
somehow have them auth and that's it?" His ruling after the options were laid out:

- **Recovery paths are exactly three.** (1) iCloud Keychain, automatic. (2) Scan a QR code from
  another signed-in device (approved earlier the same day). (3) Start Fresh, the accepted last
  resort, as built: the ask after 10 s, a filled button, a confirmation.
- **Never:** passkey-based recovery, a recovery code, a PIN, a key the server holds.
- "Keep it simple; do design the path of recovering on an account like I experienced, smooth and
  straightforward; think of the users and what they expect and cover every path they might take
  to make sense without being wordy. Keep it all elegant and smooth."

What he experienced: he signed in with the App Review account (email and code) on his Duo, whose
Apple Account differs from the phone that made the account. Messages said it was "still setting
up on this phone", looked stuck for a minute, and the way out was buried. Step 1 fixed the worst
of it; this spec designs the whole journey around it.

### Why the rejected options are out (short)

- **Sign-in alone, or a key the server holds:** a sign-in proves who you are to the server, and
  anything the server can check it can also reproduce. A key opened by sign-in alone is a key the
  server can open: encryption at rest (Telegram's cloud chats), not end-to-end. The privacy policy's
  "Plain's server cannot" would become false.
- **PIN:** safe only behind hardware that counts guesses (Signal's enclaves; WhatsApp's, Messenger's
  and Apple's HSMs, about 10 tries). On Plain's server the operator could try every 6-digit PIN in
  minutes. OPAQUE (RFC 9807) itself says a corrupted server "can run an exhaustive offline
  dictionary attack".
- **Recovery code:** honest on any server, but a code to keep is the ceremony the owner wants gone.
- **Passkey PRF:** honest and one Face ID (WhatsApp ships it since Oct 2025), but a second concept
  next to Apple and email sign-in, which the owner removed on 2026-12-05 as confusing. Researched
  facts are kept in §11 for the record.

## 1. What a new device lacks

Everything about the account is on the server already: the handle, friends, groups and blocks in
the clear, and the message history (64 MiB), the settings record and the profile sealed under keys
derived from the **account key** (protocol §9A to §9C). The only thing a new device lacks is that
key's 32-byte seed. It travels by iCloud Keychain (same Apple Account) or, from step 2, by a QR
scan from a device that has it. Without either, Start Fresh makes a new key: the friends, groups
and blocks come back, and the sealed history, settings and profile stay unreadable.

## 2. The words, and how the card moves

One card, the same on the Passport, the Messages list (a row that opens it), the intro's Messages
step and, by a button, Site Comments (new-device-keys §3.2). Its states, in order of time:

| State | Glyph | Title | Line | Buttons |
|---|---|---|---|---|
| Setting up (first 10 s, or a known device enrolling) | spinner | Setting up Messages | none | none |
| Looking, another device of the account is signed in (step 2) | spinner | Looking for your messages | They arrive by themselves from your devices on this Apple Account. | **Use Another Device** (filled), Start Fresh (plain) |
| Looking, no other device signed in (and step 1, before step 2) | spinner | Looking for your messages | They arrive by themselves from your devices on this Apple Account. | **Start Fresh** (filled) |
| Offline | `offline` | Looking for your messages (or Setting up Messages) | You're offline. | as the state it replaces, dimmed until online |
| Server unreachable | spinner | as before | Can't reach Plain. Trying again. | as before |
| Too many devices | `notSent` | Messages is on too many devices | Sign out of Messages on a device you don't use, then try again. | **Try Again** |
| Ready | `checked` (0.6 s, then the card folds away) | — | — | — |

Rules for every state:

- **Nothing without motion or an action.** A spinner means Plain is working; a still glyph means
  it waits for the person or the network. Never both still and buttonless.
- **One filled button.** The other choice is plain text under it, never a second filled button.
- **The line is the only body.** It tells the person the one fact that decides what to do: if
  their messages are on a device with this Apple Account, wait; if not, the button is for them.
  "Apple Account" replaces "iCloud Keychain" (Apple's own name since 2024; the policy says it
  too); the claim stays true, because only a device on the same Apple Account can deliver.
- **"Use Another Device" only when one exists.** The server's device list says whether any other
  device of the account is signed in and not dormant (`GET /v1/accounts/{id}/devices`,
  `signed_out`, `dormant`). With none, the scan cannot work, so it is not offered and Start Fresh
  is the filled button. A smart default, not a setting.
- **Review accounts never see Use Another Device** (the server marks them,
  `email_identities.review`): a reviewer's "other device" is another reviewer's phone.

Motion (docs/ui-motion.md tokens only):

- State to state in the same card: title and line crossfade in place (`stepFadeOut`, then
  `Motion.crossfadeDuration`); a button arriving or leaving uses `Motion.reveal`; the card's
  height follows on `Motion.content`. Nothing slides: the place does not change.
- The spinner is the system activity indicator (a wait with no known end).
- Ready: the spinner becomes `checked` with `.replace` on `Motion.quick`, `success` haptic, then
  the card folds to nothing on `Motion.content` while the list's previews crossfade in. One
  continuous change, never a pop.
- Reduce Motion: every move is the 0.2 s crossfade (`Motion.animate(_:crossfading:)`); the
  spinner rests as a still `looking` glyph; haptics stay.
- VoiceOver: the card is one element whose label is the title and line ("Looking for your
  messages. They arrive by themselves from your devices on this Apple Account."), then its
  buttons. A state change posts `.layoutChanged` to the card; Ready announces "Messages is ready."

## 3. The journey map

"Card" is §2's card. Return to Plain: what shows when the person leaves and comes back.

| # | Arrival | What they see, in order | Action | Return to Plain |
|---|---|---|---|---|
| J1 | **New account** (Apple or email, no account yet) | handle, name, then Messages ready (`celebrate` once, the Passport printed) | none | ready |
| J2 | **Same Apple Account, new phone**, iCloud Keychain on | "Setting up Messages", usually under 2 s; then the list, its chats filling as the history arrives (crossfade, no pop) | none | ready |
| J3 | **Same Apple Account, key slow** (iCloud Keychain catching up) | "Setting up Messages" 10 s, then the card "Looking for your messages" with the line; it keeps looking every 2 s and finishes by itself | wait (the line says so); Start Fresh asks first | the card at once (`keyAsked`), still looking |
| J4 | **Same Apple Account, iCloud Keychain off** | as J3; the key never comes | Use Another Device (step 2) or Start Fresh | the card |
| J5 | **Another Apple Account, the old device at hand** (the owner's case) | the card with **Use Another Device**; tap: the QR screen; the old device scans; "Bringing your messages", then ready | scan (§4) | the card; the QR screen closes when Plain leaves the front and makes a new code on return |
| J6 | **Another Apple Account, the old device exists but is not here** | the card; the person leaves it. Browsing, tabs, favorites and Site Comments reading are untouched; Messages shows the card's row on top of an empty list | come back later: the card is still there, with the same choice | the card, as long as the sign-in lives (24 h for an unbound session, then "Sign in again", then the card) |
| J7 | **No other device at all** | the card with **Start Fresh** filled | Start Fresh, confirm (§5) | — |
| J8 | **Reinstall, same phone** | sign in; the key is in iCloud Keychain (it survives the app's deletion), so J2. With iCloud Keychain off and the key gone with the app: J4 or J7 | as J2 | — |
| J9 | **Signed out, then in again** | Sign Out keeps the synced account key (protocol §4 rule 4), so J2 with no wait. A phone that was let in by a scan loses its device-only copy at Sign Out (a borrowed phone must not keep it), so it is J5 again | none, or one scan | — |
| J10 | **Two phones on two Apple Accounts, used in turn** | before step 2: each Start Fresh signs the other out (§6). From step 2: the second phone is let in once by a scan and both stay signed in | scan once | both ready |
| J11 | **The key arrives while the confirmation is up** | the confirmation stays until answered; Start Fresh then does nothing and the card is already gone (new-device-keys §4.3) | — | ready |
| J12 | **The old key arrives after Start Fresh finished** | nothing: it is a retired key. The phone keeps the current key in its own device-only slot and rewrites it to iCloud Keychain if an older copy lands (§7.3) | none | ready |
| J13 | **Offline during setup** | the card's line "You're offline."; it resumes by itself when the network returns | none | the card |
| J14 | **Server down** | "Can't reach Plain. Trying again.", retried every 10 s while Plain is in front (`messagesEnrollRetryDelay`) | none | the card |
| J15 | **Banned account** | the Passport's banned notice (as built: support, Sign Out, Delete Account); no card | as built | — |
| J16 | **Account deleted elsewhere** | the sign-in offer with "Your account was deleted from another device." (as built) | sign in to make a new one | — |
| J17 | **App Review**, reviewer's fresh phone, review address and fixed code | 10 s, the card with **Start Fresh** filled (never Use Another Device), confirm, ready; Plain Team says hello to the new key within seconds | Start Fresh | ready |
| J18 | **iPad** | the same journeys; every "iPhone" in a string is "iPad" (the device word from `UIDevice.current.model`'s idiom, never a screen size); the QR shows on the iPad and an iPhone scans it, or the other way round | as on iPhone | as on iPhone |
| J19 | **Share sheet**, Messages not ready | the share sheet's Messages part shows one line, "Finish setting up Messages in Plain.", no friend list; Read Later and Add to Favorites work as always | none in the sheet (an extension cannot open the app); the next Plain launch shows the card | — |
| J20 | **Site Comments**, Messages not ready | reading works; the composer is **Finish Setting Up to Comment** (as built), opening the Passport's card. From step 1b a phone still setting up may comment, so the button goes away | Finish Setting Up | — |
| J21 | **Old device, after another phone started fresh** | §6's notice | Sign In Again | the notice |

## 4. Use Another Device (step 2): the scan

### 4.1 Which device does what

The new device shows the code; the old device scans it, the way WhatsApp's and Signal's transfers
work, so people who know those apps find it familiar.

The old device needs no row to find: **the code is a link** (`plainbrowser://join#<payload>`), so
the old phone's own **Camera app** opens Plain straight to the question. The new phone says
"camera", the one thing everyone knows how to open. For a person already inside Plain, the
Passport's scanner (Scan a Code, the one that adds friends) reads the same code. No new row.

### 4.2 Screens

New device, tapping Use Another Device:

```
  Cancel                                   (nav)

            Scan This Code
     [            QR            ]
   Open the camera on another device
        signed in as @abe.
```

- One line, naming the account so the person picks the right device.
- The code lives 5 minutes; at 4.5 minutes a new one crossfades in (`Motion.crossfadeDuration`),
  so it never expires on screen. Leaving Plain closes the screen; returning reopens the card.
- Brightness: the code sits on paper at full contrast; Plain does not change screen brightness.
- VoiceOver: "Code for your other device. Open the camera on another device signed in as @abe and
  point it here." Reduce Motion: the code changes by crossfade only.
- When the old device has allowed: the code crossfades to a spinner and "Bringing your messages",
  then the card's Ready (§2). No button.
- Cancel: back to the card, where Start Fresh still is. Never a dead end.

Old device, after the Camera opens Plain (or the Passport's scanner reads the code):

```
   Let This iPhone In?
   It signed in with your email 2 min ago.
   It will see all your messages. Allow it
   only if you're holding it.

   [ Allow ]          (Face ID or the passcode)
     Cancel
```

- The middle line comes from the server (§4.4: the new phone's sign-in method and time). It is
  what tells a person they did not just sign in, which is the defense against a code sent to them
  by someone else.
- After Allow: the sheet closes on `Motion.surfaceLeave`, `success` haptic, toast "Sent to your
  iPhone." Nothing else changes on the old device.
- Refusals, one line each, with OK: "This code is for another account." / "This code has
  expired. Make a new one on your iPhone." / "Messages is on too many devices. Sign out of
  Messages on a device you don't use, then try again." / "Sign in to Messages as @abe first."
  (Plain on the old device is signed out; signing in there on the same Apple Account gets the key,
  then the scan works.)
- VoiceOver reads the title, both lines and the buttons in that order.

### 4.3 What the person coming from another app expects (step count)

| App | New device with the old one at hand | Steps |
|---|---|---|
| WhatsApp (iPhone to iPhone, since 2023) | new phone registers with the number and shows a QR code; old phone: Settings, Chats, Transfer Chats to iPhone, Start, scan | ~5 |
| Signal (iOS transfer, 2020) | new phone verifies the number, "Transfer from iOS Device", shows a QR; old phone confirms and scans; old phone's Signal is cleared | ~5 |
| Instagram (E2EE chats) | the PIN, or "a one-time code on another device", or automatic from a key in iCloud Drive on the same Apple Account | 2 to 4 |
| iMessage | same Apple Account: messages sync by themselves; no path for another account | 0 |
| Telegram | sign in, everything is there (cloud chats are not end-to-end) | 0 |
| **Plain** | same Apple Account: 0. Otherwise: Use Another Device, point the old phone's camera, Allow with Face ID | 3 |

### 4.4 Protocol outline

From new-device-keys §3.4, settled here:

1. **New device** (unbound session of the account) makes `join_id` (16 random bytes), a 32-byte
   secret `S`, an HPKE key pair `En` (X25519), and its device key `Dn`. It registers the join:
   `POST /v1/account/joins {join_id}`. The server stores the join with the session's id, account,
   sign-in method and time; it learns nothing secret.
2. **The code** carries `account_id`, `join_id`, `S`, `En`'s public key, `Dn`'s public key, and the
   device word (iPhone, iPad). `S` and `En` travel only through the camera.
3. **Old device** (bound, holding the account key): reads the code, refuses another account,
   `GET /v1/account/joins/{join_id}` for the method and time to show, checks the 5-device cap,
   asks, and after Allow (Face ID or the passcode, `LAContext`) seals the account key's seed to
   `En` with **HPKE PSK mode** (RFC 9180, CryptoKit), `psk` = `S`, `info` =
   `label("plain.devicejoin.v1") || account_id || join_id || Dn`. It writes
   `PUT /v1/account/joins/{join_id} {enc, blob}` once.
4. **New device** polls `GET /v1/account/joins/{join_id}/blob` every 2 s while the code shows (the
   read deletes the row), opens the blob, checks that the seed's public key signs the server's
   head device list, keeps it **device-only** (`account-key-local.<account id>`: it must not enter
   another Apple Account's iCloud Keychain), and enrolls with the ordinary `POST /v1/devices`.
   History, settings and profile then fill as on a same-Apple-Account phone.
5. **No history across keys.** A phone whose store was written under another key never reseeds
   the history log after a join (new-device-keys §3.4).

What each party can do:

| Who | Can | Cannot |
|---|---|---|
| The server, malicious or breached | see that a join happened, when, for which account; withhold or delete the blob | open the blob (no `En` private key, no `S`), forge one the new device accepts (no `S`), add a device without the account key's signature |
| Someone who photographs the code over the shoulder | nothing useful: the blob is sealed to `En`, whose private half never leaves the new device | open anything, or finish the join |
| Someone with only the email inbox, who sends the person their own code ("scan this to verify") | get the key **only if** the person scans it inside Plain and taps Allow, past "It signed in with your email 2 min ago" and "Allow it only if you're holding it", with Face ID | trigger anything remotely: there is no push, no remote Approve, nothing to flood |
| Another app that claims the `plainbrowser://` scheme on the old phone | read `S` and `En`'s public key | open or forge anything: the seed is only sealed by Plain after Allow, to `En`, whose private key is on the new device |

Rules: a code lives 5 minutes on screen; the server row lives 10 minutes and is read once; at most
3 live joins per account; Allow needs the old device to be bound and to hold the current key; the
new device must be signed in to the same account (its unbound session registered the join).

### 4.5 Server pieces (step 2)

- **Migration** `00NN_device_joins.sql`, the next free number when it lands. Today dev's last is
  `0029_accept_proof.sql`; branch `report-alerts` holds `0030_report_alerts.sql`. Expect 0031.
  Shipped migrations are never edited. Table: `join_id` (pk), `account_id`, `session_id` (the new
  device's), `method`, `signed_in_at`, `enc`, `blob` (≤ 512 bytes), `expires_at` (now + 10 min).
  A job deletes expired rows every 10 minutes; account deletion and `identity/replace` delete the
  account's rows.
- **Routes:**
  - `POST /v1/account/joins` `{join_id}`: unbound session with a handle; 201. 429 past 3 live.
  - `GET /v1/account/joins/{join_id}`: bound session of the same account; `{device, method,
    signed_in_at}`; 404 `not_found` (expired, used or another account: one answer for all).
  - `PUT /v1/account/joins/{join_id}` `{enc, blob}`: bound session of the same account, the
    account key present (the device is in the current list); once (409 `join_used`).
  - `GET /v1/account/joins/{join_id}/blob`: the session that registered it; 204 until written;
    200 `{enc, blob}` once, deleting the row.
- **Limits:** joins 10 an hour per account; blob polls 40 a minute per session; scans' GET 30 an
  hour per account.
- **Old builds keep working:** they never call these routes and see a joined device as any new
  device of the account. A new app on an older server gets 404 on `POST /v1/account/joins` and
  does not offer Use Another Device.
- **Privacy policy** gains, in both copies (new-device-keys §4.2): "When you let another of your
  devices into Messages, a sealed copy of your key passes through our server for up to 10 minutes.
  We cannot open it."

## 5. Start Fresh, and the first minutes after

Confirmation (as built, tense fixed so it describes what will happen):

- Title: **Start fresh on this iPhone?**
- Line: **This iPhone won't get your earlier messages. Your other devices will be signed out of
  Messages, and friends will see that your key changed.**
- Buttons: **Start Fresh** (destructive), **Cancel**.

After the tap: the card's button gives way to the spinner and "Setting up Messages" (seconds),
then Ready. The first minutes:

| Thing | What the person sees |
|---|---|
| Friends, groups, blocks | the list fills at once from the server, every chat there, no previews |
| A chat they open | empty, with one centered line at the top, once: **Earlier messages aren't on this iPhone.** (a state line like the key-change notice, not a hint: it answers "where are my messages?" where the question is asked) |
| Name and photo | asked once, the existing sheet ("What should friends call you?"), prefilled with the name Apple sent if any |
| Read Receipts, pins | defaults (Read Receipts On, nothing pinned) |
| Their friends | an unverified friend's chat gets the quiet row "Abe's key changed." with Check Code; a friend who verified them sees the Accept card and holds until they accept |
| New messages | arrive and send at once with every friend who did not verify; with a verified friend, after the friend accepts |
| Their other devices | §6 |

## 6. The device that was signed out

Before step 2, Start Fresh on a phone with another Apple Account signs the first phone out, and
J10 can bounce between two phones. The notice there (replaces "Messages was set up on another
device. Sign in again to use it here."):

```
  [glyph: devices]  Messages started fresh on another device
                    Your messages here stay on this iPhone.
  [ Sign In Again ]
```

- The line answers the first fear (did I lose what is here?). Local messages stay; they are not
  deleted by the sign-out.
- Signing in again there: the new key is not on this Apple Account, so the card. Before step 2
  the only way on is Start Fresh, which signs the other phone out in turn. **Acceptable until
  step 2** (rare: two Apple Accounts on one person's two phones, both in daily use), because
  each step is said before it happens; the confirmation names it.
- **How step 2 ends it:** on the signed-out phone the card offers Use Another Device (the other
  phone is signed in), one scan, and both stay in.

## 7. Limits and abuse (step 1b)

### 7.1 Server limits

- `identity/replace` (Start Fresh): **3 a day per account**, counted after the re-authentication;
  the 4th answers 429 `rate_limited` with `retry_after_s`, shown as "Too many tries. Try again
  tomorrow." under the button.
- Replacement **ends every other session of the account** (bound and unbound), not only the old
  list's devices, so a recovery is clean.
- Comments accept an unbound session of an account with a handle (new-device-keys §3.5).

### 7.2 Someone with only the email inbox

They can sign in and Start Fresh. Then: friends who never verified send new messages to them with
a quiet "Abe's key changed."; friends who verified hold; the person's devices are signed out with
§6's notice. They **cannot read any earlier message**: the history is sealed under the old key,
and old devices keep their own copies. Owner's ruling: Start Fresh stays the last resort with no
waiting period.

Is the notice enough? On the person's own devices it is loud (they are signed out, and §6 says
why). What it lacks is a way to say "this wasn't me"; the remedy is the same either way (sign in
again, which needs the inbox too, so secure the email). Recommended: no "wasn't you" line in the
app; an email to the account's address when a Start Fresh happens ("Messages started fresh on a
new device.") is the owner's call (§10, item 3). Sign in with Apple accounts have no email to send
it to and are guarded by Apple's own sign-in.

### 7.3 Key slots (needed by step 2, and by J12)

The account key lives in two slots: the synchronizable iCloud Keychain item (today) and a
device-only copy (`account-key-local.<id>`, new). Reads prefer the device-only copy; enrollment
uses whichever signs the server's head list. A synced copy that does not match the head list is
a retired key: ignored, and overwritten with the current one if this device holds it. Sign Out
keeps the synced one (as today) and deletes the device-only one, so a borrowed phone keeps nothing;
Delete Account and a replacement elsewhere delete it too.

## 8. Build plan

### 8.1 Safe for 1.0 (copy and polish on top of step 1; app only; small)

| Item | Change | Risk |
|---|---|---|
| a | The card's line: "They arrive by themselves from your devices on this Apple Account." (was "…from a device that shares your iCloud Keychain.") | string |
| b | The confirmation's tense: "…will be signed out of Messages, and friends will see that your key changed." | string |
| c | The signed-out device's notice (§6): title and line, Sign In Again | string + one glyph |
| d | Offline and server-down lines in the card (§2) if step 1 does not show them already | small |
| e | Ready: `checked` then fold, `success` haptic, previews crossfade (if step 1's strip shows a pop) | motion only |
| f | Share sheet line when not ready (J19): "Finish setting up Messages in Plain." | small, extension |

Not for 1.0: the empty chat's line (§5; needs the engine to know a chat predates the key) and
Use Another Device (step 2).

### 8.2 Later steps

| Step | What | Size |
|---|---|---|
| 1b | Server: replacement limit 3/day, end every other session on replacement, comments with an unbound session; app: comment while setting up | ~250 lines Go + tests, ~100 Swift |
| 2 | Use Another Device: migration, 4 routes, the code and scanner path, HPKE PSK seal, device-only key slot, "Use Another Device only when one exists", the empty chat's line, policy sentence | ~400 Go + tests, ~900 Swift + tests, one UI pass (matrix, frame strips) |
| 3 | The device picker for "too many devices" (protocol §5); an email on Start Fresh if the owner wants it | small each |

Step 2 can ship as the first update after 1.0.

## 9. Every screen, sketched

```
CARD · setting up                CARD · looking, other device     CARD · looking, none
[spin] Setting up Messages       [spin] Looking for your messages [spin] Looking for your messages
                                 They arrive by themselves from   They arrive by themselves from
                                 your devices on this Apple       your devices on this Apple
                                 Account.                         Account.
                                 [ Use Another Device ]           [ Start Fresh ]
                                   Start Fresh

CARD · offline                   CARD · too many devices          LIST ROW (any not-ready state)
[wifi.slash] Looking for your    [!] Messages is on too many      [looking] Looking for your
messages                         devices                          messages                    >
You're offline.                  Sign out of Messages on a
                                 device you don't use, then try
                                 again.
                                 [ Try Again ]

QR (new device)                  ALLOW (old device)               CONFIRM START FRESH
Cancel                           Let This iPhone In?              Start fresh on this iPhone?
      Scan This Code             It signed in with your email     This iPhone won't get your
   [        QR        ]          2 min ago.                       earlier messages. Your other
 Open the camera on another      It will see all your messages.   devices will be signed out of
 device signed in as @abe.       Allow it only if you're          Messages, and friends will see
                                 holding it.                      that your key changed.
                                 [ Allow ]                        [ Start Fresh ]  (destructive)
                                   Cancel                           Cancel

QR · allowed (new device)        SIGNED-OUT DEVICE                EMPTY CHAT AFTER START FRESH
[spin] Bringing your messages    Messages started fresh on        Earlier messages aren't on
                                 another device                   this iPhone.
                                 Your messages here stay on
                                 this iPhone.
                                 [ Sign In Again ]

SITE COMMENTS (not ready)        SHARE SHEET (not ready)          OLD DEVICE · refusals
… comments …                     Finish setting up Messages in    This code is for another account.
[ Finish Setting Up to Comment ] Plain.                           This code has expired. Make a new
                                 (Read Later, Add to Favorites)   one on your iPhone.
```

## 10. For the owner

1. **"Use Another Device" filled, Start Fresh plain, when another device is signed in; Start Fresh
   filled when none is** (step 2). Recommended: yes; the server already knows, so the screen never
   offers a scan that cannot work, and the reviewer never sees it.
2. **The QR code is a link the old phone's Camera opens** (no new row to find). Recommended: yes.
3. **An email to the account's address on every Start Fresh.** Recommended: yes, one plain email,
   in step 1b; it reaches the owner of an inbox even when the attacker also reads it.
4. **The empty chat's one line after Start Fresh.** Recommended: yes, with step 2.
5. **Two phones on two Apple Accounts sign each other out until step 2.** Recommended: accept for
   1.0 with §6's notice.

## 11. Research kept for the record (read 2026-12-09)

Passkey PRF (rejected): `ASAuthorizationPublicKeyCredentialPRFAssertionInput`,
`…PRFRegistrationInput` (`checkForSupport`), `…PRFAssertionOutput` (`first`, `second`), iOS 18.0+;
Apple: the keys "are available anywhere the passkey is available"; hybrid PRF was wrong on iOS
18.0 to 18.3, fixed in 18.4; Google Password Manager passkeys all support PRF; third-party
managers vary (Bitwarden 0 % on iOS Safari in Corbado's Sept 2026 tests).

Sources:
[Apple PRF assertion input](https://developer.apple.com/documentation/authenticationservices/asauthorizationpublickeycredentialprfassertioninput-swift.struct),
[PRF registration output](https://developer.apple.com/documentation/authenticationservices/asauthorizationpublickeycredentialprfregistrationoutput-swift.struct),
[Apple forum 764730, hybrid PRF](https://developer.apple.com/forums/thread/764730),
[Corbado PRF guide, 2026-09-29](https://www.corbado.com/blog/passkeys-prf-webauthn),
[Signal Secure Value Recovery](https://signal.org/blog/secure-value-recovery/),
[Signal Secure Backups, 2025-09-08](https://signal.org/blog/introducing-secure-backups/),
[Signal iOS device transfer, 2020-06-09](https://signal.org/blog/ios-device-transfer/),
[WhatsApp E2EE backups, 2021](https://engineering.fb.com/2021/09/10/security/whatsapp-e2ee-backups/),
[WhatsApp passkey backups, 2025-10-30](https://blog.whatsapp.com/encrypting-your-whatsapp-chat-backup-just-got-easier),
[WhatsApp QR transfer, MacRumors 2023-05-03](https://www.macrumors.com/2023/05/03/whatsapp-transfer-chats-without-icloud/),
[Instagram: restore E2EE messages](https://help.instagram.com/181498768075970),
[Messenger Labyrinth whitepaper, Dec 2023](https://engineering.fb.com/wp-content/uploads/2023/12/theLabyrintHencryptedMessagestorageProtocol_12-6-2023.pdf),
[Apple iCloud Keychain escrow](https://support.apple.com/guide/security/escrow-security-for-icloud-keychain-sec3e341e75d/web),
[Apple iCloud data security](https://support.apple.com/en-us/102651),
[Telegram FAQ](https://telegram.org/faq),
[Matrix key backup](https://spec.matrix.org/latest/client-server-api/),
[OPAQUE, RFC 9807](https://www.rfc-editor.org/rfc/rfc9807.html),
[Matthew Green on software realms, 2025-06-09](https://blog.cryptographyengineering.com/2025/06/09/a-bit-more-on-twitter-xs-new-encrypted-messaging/).

Not confirmed on a device: that iOS Camera offers to open a `plainbrowser://` code in Plain (if
not, the code is plain data and the new phone's line becomes "Open Plain on another device signed
in as @abe and tap Scan a Code."); WhatsApp's exact iPhone menu path (from press coverage, not its
help center, which did not load).

## 12. Review

Codex and Neon, adversarial, in parallel: `build/key-recovery-design-proof/reviews/`. Findings and
handling: below, after the rounds.
