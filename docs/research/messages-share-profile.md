# Messages: sharing your Passport in person

**Built:** the Passport's QR code (`FeatureUI/Passport/PassportQR.swift`) and People Nearby
(the `Nearby` module, `FeatureUI/Nearby`). Where this draft and the code differ, the code and
`docs/decisions.md` win.

Original status: research and design, draft 4, 2026-12-04, branch `msg-nearby`. Docs only: no app or
server code. Owner, 2026-12-04: "add a way to share your profile with BLE or QR code or both;
make the UI elegant and sexy." Owner clarifications the same day: "elegant and sexy" means
Plain's own style (its materials, type, spacing, `Motion` values and haptics), no new effects;
and permissions get a section of their own (section 7).

## Purpose

Decide how two people standing together add each other in Messages, and specify it exactly: the
methods, what gets verified, the code's bytes, every screen and state, the motion and haptics,
the permissions, the strings, the tests and the device proofs.

## Depends on

| Doc | Assumption made here |
|---|---|
| `docs/research/messages.md` §7 | The Passport card: front with a tilt sheen, back with a QR code that adds you; tap flips it. The code is `https://plainbrowser.com/@handle`, routed by Plain itself and `plainbrowser://` (no universal links for default-browser apps) |
| `docs/research/messages-placement.md` | Add a friend: Passport → Share My Link, Scan a Code, exact handle search. Camera asked only on Scan a Code. Never contacts or local network. Motion and haptic vocabulary (§9) |
| `docs/research/share-plain.md` | Add a Friend sheet with Invite a Friend; `/@<handle>` page with Get Plain and Open in Plain, whose script builds `<scheme>://add/<handle>#k=…`; the invite gate in the alpha |
| `docs/messages-protocol.md` §5, §6, §8, §9, §13 | Pins (`tofu`, `verified`, `changed` with a candidate); Accept after an identity change; envelope classes; bodies; the code fingerprint `k` = base64url(`SHA-256(label("plain.keyfp.v1") ‖ account_key)[0:16]`) |
| `docs/messages-api.md` §4, §8 | `GET /v1/handles/{handle}` (60 an hour); `GET /v1/accounts/{id}/devices` (`deleted`, `list: null`); DM requests (one `message` bundle before accept, `request_pending`) |
| `docs/messages-auth.md` §6.4 | Handle rules: 3 to 20 of `a-z 0-9 . _` |
| `docs/research/permissions-states.md`, `docs/ui-reference.md` | No pre-prompts; nothing right after a no; later, one line with Settings; the real cause named ("Cellular data is off for Plain.") |

## Bottom line

- **Methods: the QR code, and Share My Link through the share sheet. No Bluetooth, no
  Multipeer, no Nearby Interaction.** The QR asks one permission (camera, only on Scan a Code)
  and is the only method that checks, by sight, that the key Plain will use is the one on the
  other person's screen. Share My Link asks none, and its share sheet includes AirDrop, which
  already covers phones held close. Each radio method adds a new system prompt on both phones and
  still could not check a key without a comparison step (section 2).
- **A scan verifies the person scanned.** Ben's card shows a QR with his handle and his key
  fingerprint `k`. Ana scans it in Plain; Plain compares Ben's key with `k`; Ben gets a seal on
  Ana's phone. For both seals, both scan, which the scanner's **My Code** button makes one tap.
  This is Signal's model; section 3 shows why one scan cannot honestly verify both sides.
- **Ben feels the scan on his side.** The code also carries a one-time number `n`. Ana's phone
  returns it to Ben's in a small `met` message, so Ben's phone, still showing the card, knows
  this request comes from the scan: "@ana scanned your code." rises under his card with Add. It
  is a convenience, not a proof, and it grants no trust.
- **What the user sees:** a seal next to the name. Person info: "Verified", footer "You scanned
  Ben's code, and it matched."
- **People without Plain:** the same QR is a normal link. The system camera opens
  `plainbrowser.com/@ben` with Get Plain and Open in Plain. In the alpha they also need an
  invite (accepted limit, section 9).
- **The look is Plain's:** the card is the intro's paper card; its back is light paper with ink
  modules; the scanner is the camera under the gallery's dim with glass Done and My Code
  capsules; the found card is a paper sheet with Plain's pinned header. Every motion is an
  existing `Motion` value; haptics are the existing kinds, only for outcomes after a wait.
- **Changes elsewhere:** one body kind (`met`) and one fragment member (`n`) in the protocol, one
  pinning sentence corrected, one camera purpose string, rows in the placement plan. No API,
  server or web page change.

## 1. Research

### What an iOS 27 app can do in person

| Technology | What it gives a third-party app | Permission | Source |
|---|---|---|---|
| QR generation, `CIQRCodeGenerator` | A QR image from bytes; `inputCorrectionLevel` L, M, Q, H (about 7, 15, 25, 30 % of codewords recoverable) | None | Core Image filter reference |
| Scanning, AVFoundation | `AVCaptureSession` + `AVCaptureMetadataOutput` with `.qr`; corners of each code; `rectOfInterest`; `AVCaptureDevice.RotationCoordinator` for preview rotation without reading orientation | Camera (`NSCameraUsageDescription`); prompt on `AVCaptureDevice.requestAccess` or first session use | Apple, AVFoundation |
| Scanning, VisionKit `DataScannerViewController` | A full scanner view with system highlights and guidance. `isSupported` (hardware) and `isAvailable` ("granted your app access to the camera and there are no restrictions") | Camera | [Apple, DataScannerViewController](https://developer.apple.com/documentation/visionkit/datascannerviewcontroller) |
| System Camera app | Recognizes a QR URL and offers to open it in the default browser. With Plain as default, the link loads in Plain | None (the user's own camera) | Plan §7.5 |
| Core Bluetooth | Foreground advertising carries a local name and service UUIDs, "best effort" in limited space; in the background the local name is not sent and UUIDs move to an "overflow area" only iOS scanners read. Exchanging a payload needs a GATT connection | Bluetooth (`NSBluetoothAlwaysUsageDescription`); the prompt appears when a `CBManager` is created | [Apple forums, DTS](https://developer.apple.com/forums/thread/119398); [advertising data](https://developer.apple.com/documentation/corebluetooth/advertising-data) |
| MultipeerConnectivity | Peer discovery and an encrypted session over Wi-Fi and Bluetooth, with no identity check of its own | Local Network (`NSLocalNetworkUsageDescription`) plus `NSBonjourServices` (`_service._tcp`, `_service._udp`). iOS gives no API to read this permission's state | [WWDC20, Local network privacy](https://developer.apple.com/videos/play/wwdc2020/10110/); [Local Network Privacy FAQ](https://developer.apple.com/forums/thread/663874) |
| Nearby Interaction | Distance and direction by Ultra Wideband, only after the two apps swap discovery tokens over another channel | `NSNearbyInteractionUsageDescription`; prompt on the first `NISession.run` | [WWDC21 10165](https://developer.apple.com/videos/play/wwdc2021/10165/); [Apple forums](https://developer.apple.com/forums/thread/692633) |
| UWB hardware | iPhone 11 to 14 (U1), 15 and later (U2), iPhone Air. **None** on iPhone SE (all) and 16e; 17e reported without (unverified). No iPad mini has it | — | [Apple, UWB availability](https://support.apple.com/109512); [MacRumors, 16e](https://www.macrumors.com/2025/02/20/iphone-16e-lacks-ultra-wideband/) |
| NameDrop | Contacts only; no API for apps | — | Apple |
| AirDrop | Any app's share sheet. Since iOS 17, holding two unlocked iPhones together starts an AirDrop of what is being shared; Apple: "try holding them together to share via AirDrop" | None for the app | [Apple, AirDrop](https://support.apple.com/119857); [MacRumors](https://www.macrumors.com/how-to/ios-share-files-media-airdrop-proximity/) |

Unverified, so device proofs (section 12): that holding phones together starts AirDrop while
**Plain's** share sheet is open (reports name photos and Safari pages), and that an AirDropped
link opens in the default browser rather than Safari.

### How others did it, and what went wrong

| Product | How | Lesson for Plain |
|---|---|---|
| Signal | Safety number as a QR; scanning marks verified "on your side only". 2016: people scanned the wrong contact's code, so Signal removed identifiers from the code ([Signal](https://signal.org/blog/safety-number-updates/)) | Verification is per side unless something carries it back. Plain's code carries the handle, and the found card shows it, so a wrong person can't pass unseen. Verifying both sides takes two scans, as in Signal: a code can be photographed or forwarded, and nothing else carries proof back (section 3) |
| WhatsApp | A QR in Settings that adds you; "Reset QR code" makes old codes stop working ([WhatsApp FAQ](https://faq.whatsapp.com/888878128766436/)) | Its code is tied to a phone number, a private thing. Plain's handle is public (exact handle search exists), so a leaked link gives nothing a search doesn't. No reset needed |
| Instagram | Nametags (2018), readable only in Instagram, replaced in 2020 by standard QR codes that any camera reads ([MacRumors](https://www.macrumors.com/2020/08/19/instagram-launches-qr-codes-worldwide/)) | Use a standard QR with a normal https link, so the system camera works and non-users land somewhere |
| Snapchat | Snapcodes, a custom code | Custom codes need the app; same lesson |
| Telegram | "People Nearby" listed users by location; removed in 2024 over "bots and scammers", with reports of locating people by triangulation ([Telegram bug tracker](https://bugs.telegram.org/c/43188)) | Never broadcast presence to strangers. A radio "people nearby" list is the same risk |
| Bump (2009–2014) | Both phones sent location and accelerometer data to a server that matched bumps; simultaneous bumps failed to pair ([Wikipedia](https://en.wikipedia.org/wiki/Bump_(application))) | Matching by sensors is guesswork and sends location to a server. Plain does neither |
| Arc | The membership card as a badge ([Inverse](https://www.inverse.com/input/design/the-browser-company-arc-design-interview)) | Plain's Passport already is that card; its back is the code |

## 2. The methods

### Chosen

1. **The QR on the Passport card's back, scanned in Plain** (Scan a Code). One permission, the
   camera, asked on that tap. Verifies the person scanned (section 3).
2. **The same QR read by any camera.** It is a normal https link: the system camera opens it in
   the default browser. In Plain it becomes the add (section 5.3); elsewhere it is the
   `/@handle` page with Get Plain.
3. **Share My Link** (exists). The share sheet carries `https://plainbrowser.com/@handle#k=…`
   (no `n`), and AirDrop is in it, including holding phones together where iOS offers it. No
   permission. The receiver's phone pins the key to `k` but shows no seal (section 3).

### Not chosen, and what each would buy

| Method | Buys | Costs | Verdict |
|---|---|---|---|
| Bluetooth LE exchange (both phones in a "Nearby" sheet) | No pointing: the other phone appears in a list | A Bluetooth prompt on both phones (a new permission for Plain). Radio is unauthenticated: anyone in range can show up, so verification needs a compared code anyway. A visible list is Telegram's People Nearby risk. Payloads need a GATT connection; behavior varies by release (truncated names on iOS 26, forum reports) | No |
| MultipeerConnectivity | Same as BLE, plus Wi-Fi speed nobody needs for 100 bytes | The Local Network prompt, which placement §8 rules out for Messages, and whose state iOS cannot report, so Plain could not show an honest "off" line | No |
| Nearby Interaction (NameDrop-like "hold phones together") | Distance, so "held together" could trigger the exchange | Needs BLE or Multipeer first for the token (two prompts), plus its own prompt; no UWB on SE, 16e, likely 17e, and iPad mini | No |
| AirDrop of the link | Already there, through Share My Link | No seal; the receiver may need "Everyone for 10 Minutes" | Kept as is |

Revisit radio only if the device proofs show people failing to scan (section 12, D1 and D2). The
code and `met` would carry over unchanged.

### Fewest permissions for the best result

| Permission | What it buys | Used |
|---|---|---|
| Camera | Scanning in Plain: the only path that verifies, and the only one that adds in one motion without leaving Plain | Yes, on Scan a Code only |
| Bluetooth | Discovery without pointing | No |
| Local Network | Same, over Wi-Fi | No |
| Nearby Interaction | Distance-triggered exchange on UWB phones | No |
| Motion (`NSMotionUsageDescription`) | Nothing: the front's tilt sheen (plan §7) reads device attitude through `CMMotionManager`, which needs no permission (only activity and pedometer data do) | No |

## 3. What is verified

**Terms.** The protocol pins each contact's account key as `tofu` (taken from the server on first
contact), `verified` or `changed` (a candidate key waits for Accept; protocol §5, §6). The user
sees only the seal and the words below.

### The fact a scan establishes

The key Plain will use for @ben is the key whose fingerprint is in the code that Plain's own
scanner just read. If that code came off Ben's own screen, a server that swapped keys would have to
change what Ben's phone displays. Plain cannot know where the code came from (a photo of Ben's
screen reads the same), so the words claim only the match, never "in person".

### Why one scan does not verify both people

Ana's phone can carry nothing back to Ben that the server could not forge. The returned `n` would
prove only that the sender saw the code. A code read by any browser (the system camera's path)
runs the `/@` page, and that page's script comes from the server, which could read `n`, put its
own key under "@ana" on Ben's first contact, and return `n` itself. So `n` grants no trust, and
Ben verifies Ana only by scanning Ana's code.

### Trust transitions

Inputs: the **provenance** (`scan`: Plain's scanner read it; `link`: any URL or
`plainbrowser://` arrival, whatever its source), the code's `k` (or none), and the contact state
**after** Plain's normal list fetch (protocol §5 runs first, so a new server key has already moved
the contact to `changed` with a candidate). `fp(x)` is protocol §13's fingerprint.

- **Staging.** For someone who is not yet a contact, the fetched list is checked by protocol §5's
  first-contact rules and held in memory only. Nothing is pinned until the table says so and the
  action passes its fences (section 5.2). A refusal leaves no contact and no pin.
- **Two kinds of `changed`.** Protocol §5 and §6 enter `changed` for a new account key
  (**identity changed**, `C` ≠ `P`) and for a device-list fork under the same key (**devices
  changed**, `C` = `P`, a different list). `k` names an account key only, so a code can settle
  the first kind and never the second.

| State after the fetch | Code | `scan` | `link` |
|---|---|---|---|
| Not a contact; server key `S` | `k` = `fp(S)` | Add pins `S` `verified` | Add pins `S` `tofu` |
| Not a contact | no `k` | Add pins `S` `tofu` | Add pins `S` `tofu` |
| Not a contact | `k` ≠ `fp(S)` | Refused, nothing pinned | Refused, nothing pinned |
| `tofu` or `verified`, pin `P` | `k` = `fp(P)` | Becomes `verified` | No change |
| `tofu` or `verified` | no `k` | No change | No change |
| `tofu` or `verified` | `k` ≠ `fp(P)` | Refused, no change | Refused, no change |
| Identity changed, pin `P`, candidate `C` ≠ `P` | `k` = `fp(C)` | Accept pins `C` `verified` (protocol §6 Accept) | Accept pins `C` `tofu` (the ordinary Accept) |
| Identity changed | `k` = `fp(P)` | Refused: the screen shows the old key, so the candidate did not come from it. Stays `changed` | Refused, stays `changed` |
| Identity changed | no `k`, or `k` matches neither | Refused, stays `changed` | Refused, stays `changed` |
| Devices changed (same key) | `k` = `fp(P)` | The key matches; the seal shows only if the pin was `verified`. The device-list choice stays with protocol §5's Accept, unchanged by the scan | No change |
| Devices changed | otherwise | Refused, no change | Refused, no change |

Every transition [app] is applied only after a fence (section 5.2, step 6). A refusal changes no
state anywhere.

### What the user sees

| Place | Verified | Not verified |
|---|---|---|
| Found card | `checkmark.seal.fill` beside the handle, in `Style.accent`; VoiceOver "Verified" | No seal |
| Conversation header | The seal after the name, at the name's cap height; VoiceOver "@ben, verified" | Nothing |
| Person info | Row "Verified", value the date ("Dec 4"); footer by method: "You scanned Ben's code, and it matched." or "You compared numbers with Ben." (the profile name, else the handle). The method and date are stored with the pin | Row "Verify" in the accent, a menu: **Scan Code**, **Compare Numbers** (section 6.7) |
| Identity changed | The seal goes; placement §5's row "Ben's identity changed." with Accept and Verify | Same |

Verified state lives on the device that scanned (protocol pins are per device). Accepted limit:
Ana's iPad shows Ben without a seal until Ana scans there too. Syncing it would be a later `sync`
op.

## 4. The code

### Bytes

```
https://plainbrowser.com/@<handle>#k=<22>&n=<22>
```

- Host: the environment's web host (`plainbrowser.com` in `prod`, `dev.plainbrowser.com` in
  `dev`; the `Info.plist` value share-plain §4.1 uses). Path `/@` + the handle, lowercase.
- `k`: protocol §13, 16 bytes as 22 base64url characters. Always on the card.
- `n`: 16 random bytes (`SecRandomCopyBytes`), 22 characters. On the card only; never in Share
  My Link or Invite a Friend.
- Longest: 26 + 20 + 3 + 22 + 3 + 22 = 96 bytes (`prod`), 100 (`dev`).

### Grammar [app]

One grammar for both transports, applied to the raw bytes before any decoding. Anything else is
"not a Plain code".

```
code      = web / scheme
web       = "https://" host "/@" handle [ "#" frag ]
scheme    = app-scheme "://add/" handle [ "#" frag ]
frag      = "k=" b22 [ "&n=" b22 ]
handle    = 3*20( %x61-7A / DIGIT / "." / "_" )   ; then auth §6.4 rules 1 to 3
b22       = 21( ALPHA / DIGIT / "-" / "_" ) ( "A" / "Q" / "g" / "w" )
host      = the environment's web host, lowercase, exactly
app-scheme = the environment's scheme (share-plain §4.3), exactly
```

- The whole string is printable ASCII. No `%` anywhere (no percent-decoding happens, so no
  encoded duplicate or encoded name can exist), no query, no port, no user info, no trailing
  slash, no other fragment members, `k` before `n`.
- `b22`'s last character is one of `A Q g w`: 16 bytes leave 4 unused bits in the 22nd
  character, which must be zero (canonical base64url). Encoding the decoded bytes again yields
  the same 22 characters.
- `n` is read only from a `scan`. On a `link` it is ignored (it is not even in the page's
  handoff today, share-plain §4.3).
- Test vectors (section 12) are shared with the `/@` page script's own fragment check, which
  keeps validating only `k`.

### Rendering [app]

- `CIQRCodeGenerator`, correction level **Q** (`FixedChoices.qrCorrectionLevel`). The generator
  picks the version; the module count is read from its output (the image's width in modules,
  minus the margin the filter adds), never assumed. At 96 to 100 bytes it is version 8, 49
  modules.
- Quiet zone: exactly 4 modules of paper on every side, added by Plain.
- **No mark inside the code.** Versions 7 and up have an alignment pattern at the center
  (version 8: rows and columns 6, 24, 42), which a center logo would cover; scanners use it for
  perspective.
- Square modules in Brand ink (`BrandArt.ink`, `0A2133`) on Brand paper (`FFF6E6`), resolved in
  the light appearance always: some scanners fail on light-on-dark. No gradients, dots or
  rounding.
- Whole pixels per module: `modulePx = floor(sidePx / (modules + 8))`, drawn with
  nearest-neighbor scaling; the QR's drawn side is `modulePx × (modules + 8)` pixels.
- Rendered on a utility queue when the code view appears, cached per (handle, `k`, `n`, pixel
  size). Never on the main thread.

## 5. Flows

### 5.1 Ben shows his code

1. Ben opens his Passport and taps the card (or **My Code**, section 6.4). The back shows.
2. **Live codes.** Each time a code is drawn the phone makes a new `n`, records its issue time on
   a monotonic clock (`ContinuousClock`), and keeps it in memory only. An `n` is live for 10
   minutes from issue (`FixedChoices.metCodeLife`), whatever is on screen. At most 4 live
   (`metCodesMax`); a fifth drops the oldest. Sign-out and a process exit drop them all.
3. **Fresh on screen.** While the back is visible and its `n` expires or is matched, a new `n` is
   made and the QR swaps in a 0.2 s crossfade (`Motion.crossfade`), so the code on screen is
   always live. Flipping to the front and back keeps the current `n` while it is live.

### 5.2 Ana scans in Plain

1. Scan a Code from the Passport, Add a Friend, the picker's field glyph, or person info's
   Verify → Scan Code (bound mode). Camera permission: section 7.
2. The scanner reads codes in its viewfinder only (`rectOfInterest`). A string is handled once
   while it stays in view; it is handled again only after it has been out of the viewfinder for
   0.5 s (so a code dismissed with Done can be scanned again by moving away and back):
   - Not a Plain code: "Not a Plain code." under the viewfinder for 2 s, `nothingThere`. Plain
     does not open other links here; the system camera already does that.
   - Ana's own handle: "That's your code.", `nothingThere`.
   - Bound mode (Verify for Ben) and another handle: "That's @ana's code.", `nothingThere`;
     scanning continues and nothing else happens.
   - Otherwise: found (step 3).
3. **Found.** The outline settles on the code, the camera stops, and the found card rises at
   once with the handle (section 6.5).
4. **Check**, off the main thread, bounded to 10 s (`scanCheckTimeout`):
   `GET /v1/handles/{handle}`, then `GET /v1/accounts/{id}/devices` through the protocol's list
   rules (cached pins and lists are used when current), then the trust table of section 3.

| Result | Found card | Haptic (section 6.8) |
|---|---|---|
| Not a contact, key matches `k` | Seal, **Add** | `success` if the check waited on the network |
| Not a contact, no `k` | **Add** | same |
| Contact, becomes or stays `verified` | Seal, **Message** | same |
| Devices changed (same key), key matches | "Ben's devices changed." over **Message**, which opens the conversation at its Accept row | same |
| `changed`, candidate matches | Seal, "Ben's identity changed." over **Accept** | same |
| Refused (table of section 3) | "This code doesn't match @ben." | `failed` |
| 404, or `deleted: true` | "This code no longer works." | `failed` |
| `list: null` (sign-up not finished) | "@ben can't get messages yet." | `failed` |
| List fails the protocol's checks (layout, signature, chain) | "Couldn't check @ben's code." | `failed` |
| Blocked by Ana | "You blocked @ben." over **Unblock** (the check then runs again) | none |
| Offline / cellular data off for Plain / server unreachable or timeout / 429 | "You're offline." / "Cellular data is off for Plain." / "Messages can't be reached right now." / "Too many lookups. Try again in a few minutes.", with **Try Again** (none for 429) | `failed` |

   While checking, the seal's slot is empty and the button disabled; after 1 s the slot reads
   "Checking…" (`FixedChoices.slowLineDelay`, the invite mint's pattern). Try Again repeats the
   check for that handle, at most 3 times per scanner session; then only Done.
5. **The action.** Add: in one storage transaction, writes the pin of section 3 and queues the
   DM's creating commit (protocol §4) in the outbox as a durable operation with its own id. The
   pin stands on its own: it records a key check that happened, whatever the commit's fate.
   Message: opens the conversation; a `scan` that upgraded the pin to `verified` was written
   before the button enabled. Accept: protocol §6 Accept with section 3's pin. Then, if a `met`
   is allowed (section 5.4), it is queued after the commit. The scanner closes and the
   conversation opens, keyboard up. No haptic: the result is on screen.
   **The commit's outcome** belongs to the outbox, not the scanner: success changes nothing on
   screen; an unknown outcome retries with the same commit (the server answers a repeat with
   `duplicate`, api §5); a definitive refusal (`not_allowed`) shows the row "Couldn't add @ben."
   with Try Again at the top of the conversation and leaves the pin as it is. Nothing is rolled
   back, so a later verification is never overwritten.
6. **Fences [app].** Every check and the action's local transaction carry the signed-in account
   id, a scanner session id and an attempt id (the outbox operation, once queued, carries only the
   account id). A result whose account, session or attempt is no longer
   current is dropped without touching state. Before any pin or Accept the app re-reads, in the
   same storage transaction: the contact's state and keys (unchanged since the check), and the
   block list (not blocked). A difference ends the attempt with "Couldn't check @ben's code." and
   Try Again. One exception: a pin that appeared since a "not a contact" check (their message
   request landed meanwhile) is no difference when it holds the checked key and is not `changed`;
   Add treats it as a contact (decisions.md, "a pin that lands during a scan"). A camera authorization answer that arrives after the scanner closed is ignored.
7. Done in the found card's header returns to scanning (the camera restarts, focus returns to
   the viewfinder). Done in the scanner closes it; focus returns to the control that opened it.

### 5.3 A link arrives instead (system camera, AirDrop, a message)

Plain loads a URL of its own web host that passes the grammar (Plain intercepts it before any
request, plan §7.5), or opens `plainbrowser://add/<handle>#k=…`:

- Signed in: the found card opens alone over the current window (no camera), with the same check
  and section 3's `link` column, so it never shows a seal. Done returns to where the user was.
- Signed out: the Passport screen first; the code is kept in memory as the pending intent
  (placement §5) and the found card opens after sign-in.
- `n` is ignored; no `met` is sent.

### 5.4 `met`: Ben's side

- **Body** (protocol §9): `{"t": "met", "n": "<22 base64url>"}`. Class `message` (1), `notify`
  `none`: it never pushes and never counts toward the badge. It renders as nothing on every
  device.
- **When Ana's phone sends it [sender]:** after a `scan` action of section 5.2 step 5, when the
  code carried `n`, and only if the DM's state allows a message bundle now: the DM was just
  created by this Add, or Ben has accepted Ana. Never while Ana's earlier request is pending (it
  would be refused `request_pending`). At most one per scan attempt; it is not retried after
  10 minutes (the `n` is dead by then) and never appears in the outbox UI.
- When it is the first bundle of a new DM, it is the request's one allowed message. Ana's typed
  messages then wait for Ben's accept as any request's do ("Waiting for Ben to accept.").
- **Ben's phone [recipient]:** on opening a `met` from a sender not blocked, while signed in: if
  `n` equals a live code, the code is consumed (one match per `n`, checked and consumed in one
  step on the receive queue) and:

| Ben's state with Ana | Under Ben's card, if a code view is on screen and Plain is active | Tap |
|---|---|---|
| A new request | "@ana scanned your code." with **Add** and **Not Now** | Add: `POST …/accept`; Ana stays `tofu` for Ben; the conversation opens. Not Now: the row leaves; the request stays |
| Already accepted | "@ana scanned your code." with **Message** | Opens the conversation |
| `changed` | "@ana scanned your code." with **Message**; the conversation shows the identity-changed row | — |

- No match, no code view on screen, or Plain inactive: nothing on the card. A request whose only
  message is a `met` shows in Requests as the handle with no preview line, with Accept, Delete,
  Block and Report (placement §5). Report sends the signed `met` as the chosen item (protocol
  §12 needs at least one), and its preview reads "This request is sent to Plain." No server
  change: a `met` is an ordinary message body.
- A `met` never changes trust (section 3).

### 5.5 Someone without Plain

| Step | What happens |
|---|---|
| Ben (no Plain) points his Camera app at Ana's card | iOS offers `plainbrowser.com`. The `/@ana` page shows "@ana", **Get Plain**, "Then come back here and tap Open in Plain.", **Open in Plain** (share-plain §4.3) |
| After install, Open in Plain | `plainbrowser://add/ana#k=…`. Sign-up (the alpha needs an invite code), then the found card (`link`) |
| Alpha, in person | Ana taps Invite a Friend; its share sheet's AirDrop hands Ben the invite on the spot |

## 6. The UI

Plain's materials and type only: paper sheets with pinned headers (`sheetTitle`), the intro's
paper card treatment, glass only on capsules floating over the camera, New York for the handle on
the card (the intro's headline face), system text styles elsewhere, `Spacing` tokens,
`Style.accent` (Lagoon resolved for paper) the only accent.

### 6.1 The Passport card

| Property | Value |
|---|---|
| Shape | ID-1 ratio, 1.586 : 1, landscape. The intro's paper card: continuous corners, radius 20 pt; 1 pt edge of `BrandArt.ink` at 8 % (`BlockingDemo`) |
| Width | min(container width − 2 × `Spacing.xl`, 400 pt) (`FixedChoices.passportCardMaxWidth`) |
| Front | Plan §7 (mark, `@handle`, "Member since December 2026", "No. 004213", tilt sheen). Theme follows Appearance. Its text stops growing at the largest non-accessibility size, since the card is a fixed object. At accessibility sizes the Passport screen adds, under the card, rows that grow and wrap: Handle, Member Since, Number |
| Back | Brand paper, resolved light in every appearance. The QR centered, side = card height − 2 × `Spacing.l` (rounded down to whole modules). The Plain mark, 24 pt, light variant, in the top leading corner `Spacing.m` in. No words: the handle is on the front, on the found card, and in VoiceOver |

Sizes on the five requested screens (pt; px per module):

| Screen | Card | QR drawn side |
|---|---|---|
| `17` (402 wide, @3x) | 354 × 223 | 190 (10 px) |
| `se` (375, @2x) | 327 × 206 | 171 (6 px) |
| `duo-outer` (466 × 678) | 400 × 252 | 209 (11 px at @3x) |
| `duo-inner` (950 × 668), Messages in the side pane | min(pane width − 48, 400) | from the pane's real width |
| `ipad-mini` (744 × 1133, @2x) | ≤ 400 × 252 | 218 (7 px) |

The Duo's scale factors and the side pane's widths come from the matrix run; the rule above
decides the rest.

**Flip.** A rotation about the card's vertical axis, perspective `m34 = −1/1000`, each face
single-sided, faces swapping at 90°.

| Trigger | Motion | Haptic |
|---|---|---|
| Tap, or VoiceOver's Show Code / Show Front | `Motion.sidePaneSettle(flicked: false)` (spring 0.32, no bounce) | none (the result is on screen) |
| Horizontal drag | Angle tracks the finger 1:1 (`MotionTracking.tracking`), 180° per card width. Release past 90°, or faster than 600 pt/s toward the other face, commits; else it returns. Settle: `Motion.sidePaneSettle(flicked:)` with the release velocity | `threshold` crossing 90°, `selection` back over it (`ThresholdLatch`; the arc in points, 10 pt hysteresis); the release after an armed threshold is silent |
| Reduce Motion | `Motion.crossfade`, 0.2 s, no rotation; drag does nothing | none |

The tilt sheen is the plan's (§7.4, §7.8), not added here. It fades out over the first 90° and
stays off on the back (glare over a code hurts scanning); `CMMotionManager` stops while the back
shows.

### 6.2 The Passport screen

```
┌────────────────────────────────────┐
│ Passport                      Done │  pinned header (sheetTitle)
│ ┌────────────────────────────────┐ │
│ │ ✻       ▓▓▓▓▓▓▓▓▓▓▓            │ │  the card, back shown:
│ │         ▓▓  QR  ▓▓▓            │ │  mark, centered code
│ │         ▓▓▓▓▓▓▓▓▓▓▓            │ │
│ └────────────────────────────────┘ │
│ ┌────────────────────────────────┐ │  Ben's row (section 5.4),
│ │ ⓐ  @ana scanned your code.     │ │  only after a match
│ │                Not Now    Add  │ │
│ └────────────────────────────────┘ │
│  Scan a Code                     › │  grouped rows (plan §7.6)
│  Share My Link                     │
│  …                                 │
```

- The card sits `Spacing.l` under the header, centered.
- **Ben's row:** a paper card under the passport card, `Spacing.m` below, the card's width.
  Leading: Ana's first letter on the lifted tile (the site tile, New York letter, 44 pt), or
  her avatar if a `profile` already arrived. Text: body, wrapping. Buttons: plain accent text,
  Add in semibold, trailing, 44 pt targets; at accessibility sizes they stack under the text.
  It arrives with `Motion.reflow` (snappy 0.3), from 12 pt below with a fade; the rows under it
  move down in the same animation. Reduce Motion: crossfade.
- VoiceOver: an announcement, "@ana scanned your code.", once. Focus stays where it was.

### 6.3 The scanner

```
┌────────────────────────────────────┐
│                          ( Done )  │  glass capsule
│░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░│
│░░░░░░╭──────────────────────╮░░░░░░│
│░░░░░░│                      │░░░░░░│  the viewfinder: clear camera
│░░░░░░│                      │░░░░░░│  outside it: Palette.galleryDim
│░░░░░░╰──────────────────────╯░░░░░░│
│░░░░░░░░░ Not a Plain code. ░░░░░░░░│  transient line, only when needed
│░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░│
│             ( ⌗ My Code )          │  glass capsule
└────────────────────────────────────┘
```

| Element | Value |
|---|---|
| Presentation | Compact width: full screen. Regular width (Duo inner, iPad): a form sheet, width min(540, safe width − 64), height min(620, safe height − 64): 540 × 604 on the Duo's inner screen, 540 × 620 on iPad mini |
| Camera | Back wide-angle camera; preset `.hd1280x720`; aspect fill; rotated by `AVCaptureDevice.RotationCoordinator` (never the device's orientation). On iPads that support it, `isMultitaskingCameraAccessEnabled = true`, so Split View keeps the camera |
| Viewfinder | Square, side = min(width − 96, height × 0.42, 300); centered horizontally, its center at 42 % of the height (50 % at compact height). Continuous corners, radius 20 (the card's). Outline 1.5 pt Brand paper (2 pt under Increase Contrast). Outside: `Palette.galleryDim` |
| Done | Glass capsule (`Glass`, interactive), "Done" semibold, trailing top, 16 pt in from the safe area, 44 pt tall |
| My Code | Glass capsule, `qrcode` and "My Code", centered, `Spacing.xl` above the bottom safe area, 44 pt. Opens the code view (6.4) over the scanner, camera stopped; closing it restarts the camera |
| Line | Footnote in `Style.ink` on an opaque paper capsule (`Palette.paperCard`, padding `Spacing.s` × `Spacing.m`), centered, `Spacing.m` under the viewfinder, so it reads over any camera image; fades in with `Motion.quick`, out after 2 s (interruption lines stay while the interruption lasts). VoiceOver announces it once |
| Compact height (phones in landscape) | Viewfinder side = min(height × 0.6, 300), centered; Done top trailing, My Code bottom trailing |
| No torch, no zoom | The codes are on lit screens; a torch adds glare |

Viewfinder sides: `17` 300; `se` 279; `duo-outer` 285; `duo-inner` 254; `ipad-mini` 260.

**Found.** The outline moves to the code's detected bounds (plus 8 pt) with `Motion.quick`, and
the preview holds that frame while the session stops on its own queue. Reduce Motion: the outline
does not move; it changes to the accent in a crossfade.

VoiceOver: the viewfinder is one element, "Viewfinder", hint "Point at a friend's Plain code.";
the found card takes focus when it appears (the user caused it).

### 6.4 The code view (My Code)

The Passport card alone, back up, on a paper sheet with the header "My Code" and Done. Its
height is its content (header, card, Ben's row when present) through a custom detent, at most
the large detent; it scrolls past that. On regular widths, the same sheet as a form sheet. Same
card, same live-code rules, same Ben's row.

### 6.5 The found card

A paper sheet over the stopped camera (compact) or inside the scanner's form sheet (regular), or
alone for a link. Pinned header (`sheetTitle`): "Add a Friend" (Add), "@ben" (Message),
"Identity Changed" (Accept); Done trailing. Height is its content (custom detent). It rises
with the system sheet presentation; in the form sheet, it slides up inside with
`Motion.popoverOpen` (0.28, no bounce). Reduce Motion: crossfade.

```
┌────────────────────────────────────┐
│ Add a Friend                  Done │
│   ┌────────────────────────────┐   │
│   │ ✻                          │   │  the front, small:
│   │                            │   │  width min(sheet − 48, 320)
│   │ @ben  ✓                    │   │  seal slot reserved
│   └────────────────────────────┘   │
│   ┌────────────────────────────┐   │
│   │            Add             │   │  the main button
│   └────────────────────────────┘   │
└────────────────────────────────────┘
```

- The mini card: the front's look (mark, `@handle` in New York), in the current appearance, no
  sheen, no member line (the wire does not carry it). The seal's slot is reserved from the
  first frame, so nothing reflows. The seal fades in with `Motion.quick`.
- The button: the system's bordered-prominent button in the accent at the large control size,
  full width minus `Spacing.xl` each side: the button of the error page's Try Again
  (`PageStateView`) and the summary (`SummaryView`). Its title follows section 5.2. A failure
  replaces the button with one footnote line and, where listed, a plain accent button.
- VoiceOver: focus moves to the card, read "@ben, verified" (or "@ben"), then the button; while
  checking, the button reads "Checking". The verdict is announced once.
- Large text: the sheet grows and scrolls. At accessibility sizes the mini card is left out and
  the handle with its seal is a title line in New York that grows and wraps; checked on `se-ax3`
  with a 20-character handle.

### 6.6 Where it lives

| Place | What is added | Why it earns the place |
|---|---|---|
| Passport | The card's back and the row **Scan a Code** (both in plan §7.6) | The card is the code |
| Add a Friend sheet | Two captioned tiles on top, in the page sheet's tile style: **Scan a Code** (`qrcode.viewfinder`) and **My Code** (`qrcode`); under them Share My Link or Invite a Friend and the handle field (share-plain §2) | In person, one scans and the other shows; both are one tap from the sheet for adding friends |
| New-message picker | `qrcode.viewfinder` at the trailing end of the empty search field, as the address field shows the microphone while empty; gone once typed in. VoiceOver "Scan a Code" | Scanning is another way to pick a person, in the thing being done |
| Person info | **Verify** (unverified only), a menu: Scan Code, Compare Numbers | Verifying is about this person |
| No back camera (an iPhone app on a Mac) | Scan a Code, the tile, the glyph and the Scan Code item are left out; My Code and Compare Numbers stay | A control that can't work does not show |

Nothing else: no prompt, tip, badge or toast invites anyone to scan.

### 6.7 Verify from person info

- **Scan Code** opens the scanner bound to Ben's account id (section 5.2 step 2). The check is
  section 5.2's, with section 3's `scan` column:
  - `tofu` and a match: the pin becomes `verified` (method scan) through the fences, **before**
    the found card shows the seal; its only control is Done, which returns to person info.
  - Identity changed and `k` = `fp(C)`: the found card shows "Ben's identity changed." and
    **Accept**, as in section 5.2; Accept returns to person info.
  - Devices changed: the found card says "Ben's devices changed." with Done; the choice stays in
    the conversation's row (protocol §5).
  - A refusal: "This code doesn't match @ben." Nothing changes.
- **Compare Numbers** opens the safety number (protocol §13): 60 digits in 12 groups of 5,
  monospaced digits, with **Mark as Verified** and the footer "Matches the number on Ben's
  phone?". It needs no camera.
  - The number is drawn from a **snapshot**: Ben's account id and the key it uses, which is the
    pin, or the candidate when Ben's identity changed (the screen then says "Ben's identity
    changed." above the number). Ana's own key completes it.
  - Mark as Verified carries the snapshot. Through the fences, it commits only if the contact's
    state still matches it: the pin becomes `verified` (method numbers), or, for a changed
    identity, protocol §6 Accept pins the candidate `verified`. If the state moved, nothing is
    written and the screen redraws with the new number.
  - The old pin and any held messages stay untouched until that commit succeeds.
  - Devices changed (same key): the number cannot choose a device list; Mark as Verified is left
    out and the footer reads "Ben's devices changed. Accept it in the conversation." with a plain
    accent button **Open Conversation**.

### 6.8 Motion and haptics inventory

All values exist in `Motion`; none is new.

| Moment | Motion | Haptic | Reduce Motion |
|---|---|---|---|
| Flip by tap | `sidePaneSettle(flicked: false)` | none | `crossfade` 0.2 s |
| Flip by drag | `MotionTracking.tracking`, then `sidePaneSettle(flicked:)` | `threshold` / `selection` at 90° | tap only |
| Code renewed on screen | `crossfade` 0.2 s | none | the same |
| Scanner opens | system presentation; the camera layer fades in over `crossfadeDuration` at its first frame (black until then) | none | the same |
| Not a Plain code / your own / another person's (bound) | line fades in `quick`, out after 2 s | `nothingThere` | the same |
| Found: outline settles | `quick` | none (the card rising is the answer) | accent crossfade |
| Found card | system sheet, or `popoverOpen` in the form sheet | none | crossfade |
| Verdict after a network wait | seal fades in `quick` | `success`; `failed` for a refusal or error. None when the verdict came from local state within the card's first frame | fade |
| Add, Message, Accept | the scanner leaves; the conversation pushes | none | system |
| Ben's row | `reflow` | none: the row is the feedback, and Ben started no task | crossfade |

The haptic rules hold: one per outcome; nothing for instant visible results; nothing from key
commands or the pointer; the verdict's haptic plays after the camera has stopped (iOS may mute
haptics while the camera runs, `ui-reference.md` rule 11); a `nothingThere` while the camera runs
may be muted, and that is accepted.

### 6.9 Reduce Transparency, Increase Contrast, dark

- Glass capsules over the camera: the system swaps them for an opaque material (`Glass`).
- Paper sheets and cards are opaque; the paper texture goes flat as everywhere.
- The card's back, its mark and its edge resolve in the light appearance in every mode; the rest
  follows Appearance.
- Increase Contrast: the viewfinder outline 2 pt, the seal in `Style.accent`'s high-contrast
  value.
- Each setting is read live: a change while a screen is up lays it out again.

### 6.10 Fold, rotate, resize

| Event | Rule |
|---|---|
| Fold or unfold while scanning | The scanner keeps running and lays out again (full screen ↔ form sheet); the session is not restarted. Mid-animation, it cuts to the end state (placement §5) |
| Fold or unfold with the found card up | It stays, laid out again; the check continues |
| Rotation | Preview by the rotation coordinator; layout from bounds |
| iPad Split View, Slide Over, Stage Manager | Multitasking camera access where supported; else the interruption line (section 7.1) |

## 7. Permissions

Plain's rules (`docs/research/permissions-states.md`, `docs/ui-reference.md` "Switched-off
features"): never at launch, never in the intro; iOS's prompt appears at the moment of a tap the
user chose; no screen before it; nothing right after a no; later, one line where it happened, with
Settings; never an alert, never a repeated nag.

### 7.1 Camera (the only permission this feature uses)

| Item | Rule |
|---|---|
| Info.plist | `NSCameraUsageDescription`, one string for the app. Today: "Websites you allow can use the camera, for video calls and photos." New: **"Websites you allow can use the camera for calls and photos. Plain also uses it to scan a friend's code in Messages."** |
| When the prompt appears | A tap on Scan a Code (any of its four places) while the status is `.notDetermined`: the scanner opens (black, capsules shown) and calls `AVCaptureDevice.requestAccess(for: .video)` at once; iOS's prompt shows over it. Never at launch, in the intro, from My Code or from a link |
| Pre-prompt | None. Plain has no pre-prompt pattern |
| Allowed in the prompt | The session starts; the first frame fades in |
| Denied in the prompt | The scanner closes. Nothing more: the user just chose |
| Denied, a later tap | The scanner does not open. Toast "Camera is off for Plain" with **Settings** (Plain's page in the Settings app), every time, since it is the user's own action (the Save Image rule). VoiceOver reads it |
| Restricted (Screen Time, a profile) | Toast "Camera is restricted", no button |
| Revoked while scanning | iOS ends Plain's process (`permissions-states.md`); it reopens with the scanner closed |
| Interrupted (`AVCaptureSession.InterruptionReason`) | The viewfinder dims fully; one line: `videoDeviceNotAvailableWithMultipleForegroundApps` "Open Plain full screen to scan."; `videoDeviceInUseByAnotherClient` "The camera is in use by another app."; anything else "The camera isn't available right now." It resumes by itself when the interruption ends |
| Runtime error (`AVCaptureSessionRuntimeError`) | One restart on the session queue; if it fails again, "The camera isn't available right now." |
| No back camera | The scan controls are left out (6.6) |
| Re-asking | iOS shows the prompt once per install. Plain never calls `requestAccess` after a decision; it reads `AVCaptureDevice.authorizationStatus(for: .video)` through `SystemAccessMonitor` (off the main thread, after the first frame and on every return) |
| Without the camera | My Code, Share My Link, handle search and Compare Numbers all work; only scanning needs it (App Review 5.1.1(iv): an alternative for people who don't consent) |
| App Review | 5.1.1(ii): the string names both uses, websites and scanning. 5.1.1(iii): only the camera, only for the task; the share sheet is the no-permission path. This is design reasoning, not a promise of review |

### 7.2 Permissions considered and not used

Written so a later change starts from facts. None of these keys are added.

| Technology | Info.plist | When iOS would prompt | States, and what Plain could show | Simulator |
|---|---|---|---|---|
| Core Bluetooth | `NSBluetoothAlwaysUsageDescription` (it would read: "Plain uses Bluetooth to find a friend's phone when you both open Nearby.") | On creating any `CBManager`, so a manager would be made only on the user's tap | `CBManager.authorization`: `.notDetermined`, `.denied`, `.restricted`, `.allowedAlways`; and `CBManagerState.poweredOff` (iOS shows its own alert unless suppressed). Denied: "Bluetooth is off for Plain" with Settings | No Bluetooth, no `simctl privacy` service: device only |
| MultipeerConnectivity | `NSLocalNetworkUsageDescription` (Plain has one, worded for pages; it would need both uses) and `NSBonjourServices` = `_plain-add._tcp`, `_plain-add._udp` | On the first browse or advertise | **No API reports the state.** A denial shows only as a search that never finds anyone, so Plain could not show an honest "off" line, which breaks Plain's rule by itself | Not asked on the simulator: device only |
| Nearby Interaction | `NSNearbyInteractionUsageDescription` | On the first `NISession.run`, once per install | Denied: the session is invalidated with `NIError.userDidNotAllow`. Needs a token over one of the above first | No UWB: device only |

### 7.3 Testing the states

| State | Simulator | Device |
|---|---|---|
| Camera not determined, allowed, denied, restricted | `xcrun simctl privacy` has **no camera service** (it lists calendar, contacts, location, photos, media-library, microphone, motion, reminders, siri). The existing `-PlainSystemAccess` launch argument stands in for the camera status, as the site-camera tests do | The real prompt, a denial, the Settings round trip, a Screen Time restriction |
| Revoked while scanning | Not possible | Settings → Plain → Camera off with the scanner up: Plain ends and reopens |
| Interruptions and runtime errors | Injected through the scanner's capture seam (section 12) | iPad Split View on a model without multitasking camera access; another app holding the camera |
| Reset between runs | `xcrun simctl privacy <sim> reset all <bundle id>` for the services it knows; `-PlainSystemAccess` for the camera | Delete and reinstall, or Settings → General → Transfer or Reset → Reset Location & Privacy |

## 8. Strings

Each answers a need; motion and symbols carry the rest.

| Text | Where | Need | Symbol or motion | Final |
|---|---|---|---|---|
| Scan a Code | Passport row, Add a Friend tile; VoiceOver for the picker glyph | The action | `qrcode.viewfinder` | as written |
| Scan Code / Compare Numbers | person info's Verify menu | Two ways to verify | — | as written |
| My Code | Add a Friend tile, scanner capsule, sheet title | Show yours | `qrcode` | as written |
| Add a Friend / Identity Changed | found card's title | Which action this is | — | as written; "@ben" when it is Message |
| Done | scanner, sheets | Leave | — | as written |
| Not a Plain code. | scanner | Why nothing happened | `nothingThere` | as written |
| That's your code. / That's @ana's code. | scanner | Same | `nothingThere` | as written |
| Checking… | found card, after 1 s | Wait | — | as written |
| Verified | person info row; VoiceOver for the seal | The key was checked | `checkmark.seal.fill` | as written; value the date |
| You scanned Ben's code, and it matched. / You compared numbers with Ben. | person info footer | How it was checked | — | as written, by method |
| Ben's devices changed. | found card, Compare Numbers | Why no change | — | protocol §5's wording |
| Ben's devices changed. Accept it in the conversation. · Open Conversation | Compare Numbers footer | Where to act | — | as written |
| Verify | person info, no seal | Act | — | as written |
| Mark as Verified · Matches the number on Ben's phone? | Compare Numbers | Act, and what to check | — | as written |
| Add / Message / Accept | found card, Ben's row | The next step | — | as written |
| Not Now | Ben's row | Later | — | as written |
| Ben's identity changed. | found card | Why Accept | — | placement §5's wording |
| This code doesn't match @ben. | found card | A refusal, with its reason | `failed` | as written |
| This code no longer works. | found card | Same | `failed` | as written |
| @ben can't get messages yet. | found card | Same | `failed` | as written |
| Couldn't check @ben's code. | found card | Same | `failed` | as written |
| You blocked @ben. · Unblock | found card | Same, and the way out | — | placement §5's wording |
| You're offline. / Cellular data is off for Plain. / Messages can't be reached right now. · Try Again | found card | Why, and retry | `failed` | existing wording |
| Too many lookups. Try again in a few minutes. | found card | Why, and when | `failed` | as written, no button |
| @ana scanned your code. | Ben's row | Who, and why now | the row's arrival | as written |
| Camera is off for Plain · Settings / Camera is restricted | toast | Blocked by a switch | — | existing wording |
| Open Plain full screen to scan. / The camera is in use by another app. / The camera isn't available right now. | scanner | Why the camera stopped | — | as written |
| Camera purpose string | iOS prompt | Why | — | section 7.1 |
| **Cut** | — | — | — | "Point your camera at a code", "Scan to add me", "Hold steady", "Added!", "Verified successfully", "In Person", "Scanned your code." on unmatched requests, "safety number", "fingerprint", "key", "The camera is too warm" |

## 9. Failure handling and accepted limits

| Failure | Handling |
|---|---|
| Check over 10 s | "Messages can't be reached right now." with Try Again; the camera stays stopped until Done |
| Two codes in view | The first decoded wins; the rest are ignored until Done |
| The same foreign code held in view | Its line and haptic once while it stays in view |
| Handle lookups | One per distinct handle per scanner session, plus up to 3 Try Again; the API's 60 an hour applies |
| Add's commit refused (`not_allowed`) | The conversation's row "Couldn't add @ben." (api wording) with Try Again; the pin stays (section 5.2 step 5) |
| Add's commit outcome unknown | The outbox retries the same commit; a repeat answers `duplicate` |
| A stale result (sign-out, another scan, a block, the contact changed) | Dropped by the fences (5.2 step 6) |
| `met` refused or not sent within 10 minutes | Dropped silently; it carries nothing the user wrote |
| `met` with a used, expired or unknown `n` | Nothing shown; the request is an ordinary one |
| Ben's app killed while showing the code | Live codes are lost; Ana's `met` matches nothing |
| A screenshot or photo of Ben's back | Anyone with it can scan it within 10 minutes and make Ben's row appear under their own handle; Ben sees the handle and decides. A photo scanned later still verifies the key it shows, which is Ben's real key; the words claim only that |
| The `/@` page's script (from the server) could read `n` from a browser | `n` grants no trust (section 3); the worst is a false "scanned your code." row, which needs the server's cooperation and a code that was opened in a browser |
| Verified on one device only | Accepted for v1 (section 3) |
| Alpha: a friend without Plain can't sign up from the code alone | Accepted while the invite gate is on: Invite a Friend (AirDrop in person) is the way in |
| AirDrop's hold-together, or an AirDropped link opening in Plain | Unverified; device proofs D4, D5. If either fails, Share My Link still works by picking a person in the sheet |

## 10. Limits and fixed choices

Each goes in `FixedChoices.swift` with its reason.

| Name | Value | Why |
|---|---|---|
| `metCodeLife` | 600 s from issue, monotonic | Long enough for a slow check; short enough that a posted screenshot soon does nothing |
| `metCodesMax` | 4 | Few codes are shown in ten minutes; bounds memory |
| `qrCorrectionLevel` | `"Q"` | 25 % recovery for glare and scratched protectors, at version 8 |
| `qrQuietZoneModules` | 4 | The QR standard's quiet zone |
| `scanCheckTimeout` | 10 s | The invite mint's bound |
| `scanRetryMax` | 3 | Enough for a signal gap; bounded against the 60-an-hour lookup limit |
| `slowLineDelay` | 1 s | "Checking…" only when the wait is noticeable (share-plain's pattern) |
| `scanLineDuration` | 2 s | Enough to read four words |
| `passportCardMaxWidth` | 400 pt | The Duo's outer screen at full width; larger reads as a poster |

## 11. Signposts and performance

Every interaction has a `PerfSignposts` entry. Budgets go into `perf/budgets.json`, and
`scripts/perf-gate.sh` runs on the device before any of this lands on `dev`; a breach blocks it.

| Signpost | Kind | Span | Budget (device, p50) |
|---|---|---|---|
| `scanner.open` | interval | tap → first camera frame shown (permission granted) | ≤ 450 ms |
| `scanner.found` | interval | metadata callback → found card's first frame | ≤ 50 ms |
| `scanner.check` | interval | found → verdict | reported (network) |
| `scanner.action` | interval | Add, Message or Accept tap → conversation's first frame | ≤ 300 ms (local work; the commit sends in the background) |
| `scanner.dismiss` | interval | Done → camera running again, or scanner gone | ≤ 300 ms |
| `passport.flip` | interval | tap → at rest | ≤ 360 ms |
| `passport.myCode` | interval | My Code tap → card's first frame | ≤ 200 ms |
| `passport.codeRender` | interval | QR render, utility queue | ≤ 30 ms |
| `met.matched` | event | Ben's phone matched an `n` | — |

Rules: `AVCaptureSession` configuration, `startRunning` and `stopRunning` run on the scanner's
serial queue; the metadata delegate runs there, parses there, and hops to the main thread only to
update UI. Nothing in this feature runs at launch. The camera stops whenever the scanner is
covered (found card, My Code), the app leaves the foreground, or the scanner closes.

## 12. Tests and proofs

### Simulator (automated)

- **Grammar (unit):** shared vectors for both
  transports: every rule of section 4 (scheme, host case, port, user info, query, trailing slash,
  `%` anywhere, handle rules, upper case, `k`/`n` lengths, alphabets and non-canonical last
  characters, order, duplicates, unknown members, missing `k`, `n` without `k`), the 96- and
  100-byte maxima. The `/@` page script's `k` check runs the same vectors in the server's tests.
  (As built: no shared vectors file was made; the app's grammar cases are in
  `Packages/PlainKit/Tests/FeatureUITests/Passport/PassportRulesTests.swift`.)
- **QR round trip (unit):** render each handle length 3 to 20, with and without `n`, at each
  screen's pixel size; decode with Vision (`VNDetectBarcodesRequest`, which runs on the
  simulator); the string comes back equal; module size is whole pixels; quiet zone is 4 modules;
  the module count matches the generator's output.
- **Live codes (unit):** issue-time life on a test clock, cap of 4, single match, renewal on
  screen, memory only, cleared on sign-out.
- **Trust table (unit):** every row of section 3 for both provenances, against a fake lookup,
  list fetch and pin store; a first-contact mismatch leaves no contact and no pin; a same-key
  device-list fork is never settled by a code; refusals change nothing; fences drop stale
  results; Compare Numbers' snapshot refuses a moved state.
- **Add's outbox (unit):** a delayed refusal after the scanner closed shows the conversation row
  and keeps the pin; a refusal arriving after a later verification leaves that verification;
  an unknown outcome retries the same commit.
- **`met` (unit + fixture):** body fixture; class 1, `notify` 0; sent only in section 5.4's
  states; never sent from a `link`; Ben's matching and every row of 5.4's table.
- **UI tests:** the capture seam sits after decoding: `-PlainScanFixture <json>` feeds decoded
  strings with their corner points, plus interruption and runtime-error events, into the same
  path the metadata delegate uses. `-PlainSystemAccess` sets the camera state. Cases: found →
  Add → conversation; foreign code; own code; bound-mode wrong person; mismatch; every camera
  state's toast; Ben's row from an injected `met`; the haptic recorder (`-PlainHapticLog`) for
  each moment of 6.8; VoiceOver labels and actions (Show Code, Show Front).
- **Matrix:** `scripts/matrix.sh --quick` rows `17`, `se`, `duo-outer`, `duo-inner`,
  `ipad-mini` for the Passport screen (front, back, Ben's row), My Code, Add a Friend, the
  scanner with a fixture, the found card; and from the full set `17-motion`, `se-ax3`,
  `17-dark`, `17-contrast`, `17-land`. The lead reads the contact sheets.

The real camera pipeline (AVFoundation optics, focus, glare) is covered only on devices.

### Device proofs (two phones; run by the lead in the owner's at-home session)

D3 and D4 need the TestFlight build, the only one with the default-browser entitlement (plan
§7.5).

| # | Proof | Pass |
|---|---|---|
| D1 | Scan latency: the Duo scanning a 17's card and an SE's card at arm's length, in daylight and a dim room, the shown screen at 30 % brightness | Found under 1 s from the code entering the viewfinder, every case |
| D2 | Angles and glare: 0°, 30°, 45°; a matte protector | Decodes at ≤ 45° |
| D3 | The system Camera app, Plain the default browser | The banner opens Plain's found card (`link`, no seal) |
| D4 | AirDrop of Share My Link to a nearby phone, Plain the default browser | The receiver lands on Plain's found card |
| D5 | Two phones held together with Plain's share sheet open | AirDrop starts, or the result is recorded |
| D6 | Camera prompt: first tap, deny; tap again (toast; Settings opens Plain's page); allow there; scan | As section 7.1 |
| D7 | Camera turned off while scanning | Plain ends and reopens with the scanner closed |
| D8 | iPad mini in Split View | With multitasking camera access supported: scanning works; else "Open Plain full screen to scan." and it resumes in full screen |
| D9 | Duo fold and unfold mid-scan | The scanner keeps running, no restart flash |
| D10 | End to end against `dev`: Ana scans Ben, Ben's row, Add on both; then Ben scans Ana from My Code | Both seals; `scanner.open`, `scanner.found` and `passport.flip` within budget |

## 13. Changes to other docs (one line each, for the lead)

- **Plan `messages.md` §7:** item 4 gains "the back is always light paper; the code carries the
  key fingerprint, so a scan in Plain verifies the person scanned; verifying both takes two
  scans"; "Finding friends" gains "no radio methods (Bluetooth, local network, Nearby
  Interaction); Share My Link's AirDrop covers phones held together".
- **Plan §14:** add device proofs D1, D3, D4, D10.
- **Placement §5:** "Add a friend": the Add a Friend sheet's Scan a Code and My Code tiles, the
  picker's empty-field glyph, person info's Verify menu. **§8:** the camera row names its four
  places and the new purpose string. **§9:** add section 8's strings and 6.8's rows; "Friend
  added" via a scan plays `success` at the verdict, not after Add.
- **Protocol §5 (Pinning), corrected:** "Scanning the Passport code pins as `verified` when the
  code's key fingerprint matches" becomes "a code read by Plain's own scanner pins `verified`
  when `k` matches; a code arriving as a link pins `tofu` to the key `k` names; a mismatch
  refuses and changes nothing (the share-profile design's table)". The old sentence was wrong
  for links, which anyone along the way can edit.
- **Protocol §8:** a matrix row `met`: class `message`, `notify` `none`.
- **Protocol §9:** body `met`: `n` (16 bytes, base64url); renders as nothing; grants no trust;
  when it may be sent (this doc, 5.4).
- **Protocol §13:** the card's code also carries `&n=` (16 random bytes, card only, 10 minutes,
  one match); the grammar of section 4.
- **Share-plain §4.3:** no change; the page keeps passing only `k`. Its fragment check runs the
  shared vectors.
- **API, auth, server:** none.
- **`Plain/Info.plist`:** the camera string of section 7.1.
- **`docs/research/permissions-states.md`:** a camera row for Scan a Code.
- **`docs/research/haptics.md` and its checklist:** rows for the flip threshold, the verdict's
  `success` and `failed`, the scanner's `nothingThere`; Ben's row plays none.

## 14. Open questions for the owner

None. Radio methods are left out on purpose (section 2); the owner can ask for them later, and
the code and `met` carry over.

## 15. Review history

- **Draft 1** (2026-12-04): written; one scan claimed to verify both people through `n`.
- **Codex round 1** (2026-12-04): adversarial review, 12 blocking and 3 polish; UX and design
  pass, 9 blocking and 2 polish. All taken in draft 2. Main changes: `n` grants no trust (the
  `/@` page's server-served script can read it), so mutual verification takes two scans and `n`
  only drives Ben's row; trust transitions by provenance (`scan` or `link`) for every state,
  including `changed`; fences on every async result; issue-time code life with renewal on screen;
  one strict byte grammar for both transports with canonical base64url and shared vectors;
  Verify bound to its person, with Compare Numbers beside it; the missing outcomes (deleted,
  no identity, bad list, runtime errors, cellular off, 429); every interaction signposted and
  gated; no new motion constant (the flip reuses `sidePaneSettle`), the seal fades instead of
  bouncing, haptics only after a network wait; pinned headers with Done on every sheet; the
  card's back holds only the code and the mark; content-sized sheets; the intro's card treatment;
  `Style.accent`; VoiceOver actions and announcements without moving focus; wording that claims
  only the match.
- **Codex round 2** (2026-12-04): adversarial, 4 blocking; UX and design, 4 blocking. All taken
  in draft 3: first-contact lists staged in memory until the check passes; identity-changed and
  devices-changed told apart, a code never settling a device-list fork; Verify's commits
  defined, Compare Numbers bound to a snapshot of the key it shows; Add's DM commit owned by the
  outbox with no rollback; the verification method stored and named in the footer; the handle
  unbounded at accessibility sizes; scanner lines on an opaque paper capsule.
- **Codex round 3** (2026-12-04, the last): adversarial, 1 blocking; UX and design, 3 blocking.
  All taken in draft 4: a `met`-only request is reported with the `met` as its item (no server
  change); devices-changed has a row in the scanner's table and Compare Numbers routes to the
  conversation's Accept; a dismissed code can be scanned again once it leaves the viewfinder;
  Ben's row plays no haptic. No fourth round was run (the brief's limit of 3); no finding is
  left open.
