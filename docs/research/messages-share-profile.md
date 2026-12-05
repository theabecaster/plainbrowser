# Messages: sharing your Passport in person

Status: research and design, draft 1, 2026-12-04, branch `msg-nearby`. Docs only: no app or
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
| `docs/messages-protocol.md` §5, §8, §9, §13 | Pins (`tofu`, `verified`, `changed`); envelope classes; bodies; the code fingerprint `k` = base64url(`SHA-256(label("plain.keyfp.v1") ‖ account_key)[0:16]`) |
| `docs/messages-api.md` §4, §8 | `GET /v1/handles/{handle}` (60 an hour); device lists; DM requests (one `message` bundle allowed before accept) |
| `docs/messages-auth.md` §6.4 | Handle rules: 3 to 20 of `a-z 0-9 . _` |
| `docs/research/permissions-states.md`, `docs/ui-reference.md` | No pre-prompts; nothing right after a no; later, one line with Settings |

## Bottom line

- **Methods: the QR code, and Share My Link through the share sheet. No Bluetooth, no
  Multipeer, no Nearby Interaction.** The QR asks one permission (camera, only on Scan a Code)
  and is the only method that proves, by sight, that the key belongs to the phone in front of
  you. Share My Link asks none: its share sheet includes AirDrop, which already covers phones
  held close. Each radio method adds a new system prompt on both phones and still could not
  verify a key without a comparison step (section 2).
- **One scan verifies both people.** Ben's card shows a QR with his handle, his key
  fingerprint `k` and a fresh one-time number `n`. Ana scans it in Plain: Plain checks Ben's key
  against `k`, so Ben is verified for Ana. Ana's phone then sends Ben a small `met` message
  carrying `n`. Ben's phone, still showing the card, sees its own `n` come back and knows Ana saw
  his screen: a row rises under his card, "@ana scanned your code.", with Add. Ana is then
  verified for Ben. No second scan, no radio, no server change.
- **Verified means one thing to the user:** a seal next to the name. Person info says "Verified
  · In Person" and the footer "Checked in person: messages reach only Ben's devices."
- **People without Plain:** the same QR is a normal link. The system camera opens
  `plainbrowser.com/@ben` with Get Plain and Open in Plain. In the alpha they also need an
  invite (accepted limit, section 9).
- **The look is Plain's:** the Passport card is paper; the back is always light paper with ink
  modules; the scanner is the camera under Plain's gallery dim with glass Done and My Code
  controls; the found card is the Passport front in miniature on a paper sheet. Every motion is
  an existing `Motion` value or one new constant in the vocabulary's range; haptics are the
  existing eight kinds.
- **Changes elsewhere:** one body kind (`met`) and one fragment member (`n`) in the protocol; the
  `/@` page script passes `n` through; one camera purpose string; rows in the placement plan.
  No API or server change.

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
| Signal | Safety number as a QR; scanning marks verified "on your side only". 2016: people scanned the wrong contact's code, so Signal removed identifiers from the code ([Signal](https://signal.org/blog/safety-number-updates/)) | Verification is per side unless something carries it back. Plain's code carries the handle, and the found card shows it, so a wrong person can't pass unseen. `n` carries it back to the other side |
| WhatsApp | A QR in Settings that adds you; "Reset QR code" makes old codes stop working ([WhatsApp FAQ](https://faq.whatsapp.com/888878128766436/)) | Its code is tied to a phone number, a private thing. Plain's handle is public (exact handle search exists), so a leaked link gives nothing a search doesn't. No reset needed; `n` is short-lived anyway |
| Instagram | Nametags (2018), readable only in Instagram, replaced in 2020 by standard QR codes that any camera reads ([MacRumors](https://www.macrumors.com/2020/08/19/instagram-launches-qr-codes-worldwide/)) | Use a standard QR with a normal https link, so the system camera works and non-users land somewhere |
| Snapchat | Snapcodes, a custom code | Custom codes need the app; same lesson |
| Telegram | "People Nearby" listed users by location; removed in 2024 over "bots and scammers", with reports of locating people by triangulation ([Telegram bug tracker](https://bugs.telegram.org/c/43188)) | Never broadcast presence to strangers. A radio "people nearby" list is the same risk |
| Bump (2009–2014) | Both phones sent location and accelerometer data to a server that matched bumps; simultaneous bumps failed to pair ([Wikipedia](https://en.wikipedia.org/wiki/Bump_(application))) | Matching by sensors is guesswork and sends location to a server. Plain does neither |
| Arc | The membership card as a badge ([Inverse](https://www.inverse.com/input/design/the-browser-company-arc-design-interview)) | Plain's Passport already is that card; its back is the code |

## 2. The methods

### Chosen

1. **The QR on the Passport card's back, scanned in Plain** (Scan a Code). One permission, the
   camera, asked on that tap. Verifies both people (section 3).
2. **The same QR read by any camera.** It is a normal https link: the system camera opens it in
   the default browser. In Plain it becomes the add (section 5.3); elsewhere it is the
   `/@handle` page with Get Plain.
3. **Share My Link** (exists). The share sheet carries `https://plainbrowser.com/@handle#k=…`
   (no `n`), and AirDrop is in it, including holding phones together where iOS offers it. No
   permission. Not verified (the key is pinned to `k`, section 3).

### Not chosen, and what each would buy

| Method | Buys | Costs | Verdict |
|---|---|---|---|
| Bluetooth LE exchange (both phones in a "Nearby" sheet) | No pointing: the other phone appears in a list | A Bluetooth prompt on both phones (a new permission for Plain). Radio is unauthenticated: anyone in range can show up, so verification needs a compared code anyway. A visible list is Telegram's People Nearby risk. Payloads need a GATT connection; behavior varies by release (truncated names on iOS 26, forum reports) | No |
| MultipeerConnectivity | Same as BLE, plus Wi-Fi speed nobody needs for 100 bytes | The Local Network prompt, which placement §8 rules out for Messages, and whose state iOS cannot report, so Plain could not show an honest "off" line | No |
| Nearby Interaction (NameDrop-like "hold phones together") | Distance, so "held together" could trigger the exchange | Needs BLE or Multipeer first for the token (two prompts), plus its own prompt; no UWB on SE, 16e, likely 17e, and iPad mini | No |
| AirDrop of the link | Already there, through Share My Link | Not verified; receiver may need "Everyone for 10 Minutes" | Kept as is |

Revisit radio only if the device proofs show people failing to scan (section 12, proof D2). The
payload and the `met` mechanism would carry over unchanged.

### Fewest permissions for the best result

| Permission | What it buys | Used |
|---|---|---|
| Camera | Scanning in Plain: the only path that verifies, and the only one that adds in one motion without leaving Plain | Yes, on Scan a Code only |
| Bluetooth | Discovery without pointing | No |
| Local Network | Same, over Wi-Fi | No |
| Nearby Interaction | Distance-triggered exchange on UWB phones | No |
| Motion (`NSMotionUsageDescription`) | Nothing: the front's tilt sheen reads device attitude through `CMMotionManager`, which needs no permission (only activity and pedometer data do) | No |

## 3. What is verified

**Terms.** The protocol pins each contact's account key as `tofu` (taken from the server on first
contact), `verified` or `changed` (protocol §5). The user sees only the seal and words below.

### The rule

| How Ana got Ben | Ben for Ana | Ana for Ben |
|---|---|---|
| Ana scanned Ben's card **in Plain**, `k` matches | `verified` | `verified` if Ben's phone matches the `n` of Ana's `met` and Ben taps Add (or Accept); else `tofu` |
| Ana opened Ben's code from the **system camera** or any link with `k` | Pinned to `k` as `tofu`: a different server key is refused (protocol §5's mismatch rule), but no seal. Plain can't tell a camera from a forwarded link | Same as above: `n` decides |
| Share My Link, handle search, an invite | `tofu` | `tofu` |

Why the scan verifies Ben: the code came off Ben's own screen, optically, into Plain's own
scanner. A server that substituted keys would have to change what Ben's phone displays.

Why `n` verifies Ana: `n` is 16 random bytes made on Ben's phone, shown only in the QR, carried
only in URL fragments (never sent to a server), and accepted once. The `met` that returns it is
signed by a device in Ana's signed device list. Only someone who saw Ben's screen in the last
minutes can send it, and Ben sees the handle before he taps Add.

Why a link does not verify: whoever passed the link along could have edited `k`.

### What the user sees

| Place | Verified | Not verified |
|---|---|---|
| Found card (scanner) | `checkmark.seal.fill` in the accent beside the handle, VoiceOver "Verified" | No seal |
| Conversation header | The seal after the name, 0.8 × the name's cap height, VoiceOver "@ben, verified" | Nothing |
| Person info | Row "Verified", value "In Person"; footer "Checked in person: messages reach only Ben's devices." | Row "Verify" (accent), which opens the scanner (section 6.7) |
| Identity changed | The seal goes; the existing row "Ben's identity changed." with Accept and Verify (placement §5) | Same |

Verified state lives on the device that scanned or matched (protocol pins are per device).
Accepted limit: Ana's iPad shows Ben unverified until Ana scans there too. Syncing it is a later
`sync` op, not in v1.

## 4. The code

### Bytes

```
https://plainbrowser.com/@<handle>#k=<22>&n=<22>
```

- Host: the environment's web host (`plainbrowser.com` in `prod`, `dev.plainbrowser.com` in
  `dev`, the same `Info.plist` value share-plain §4.1 uses). Path `/@` + the handle, lowercase.
- `k`: 22 base64url characters, protocol §13. Always present on the card.
- `n`: 22 base64url characters (16 random bytes from `SecRandomCopyBytes`). On the card only;
  never in Share My Link or Invite a Friend.
- Longest: 26 + 20 + 3 + 22 + 3 + 22 = 96 bytes (`prod`), 100 (`dev`). Byte mode.

### Parsing [app]

A scanned string (or a loaded URL of Plain's own web host) is a **Plain code** only if all hold;
otherwise it is "not a Plain code":

1. Parses with `URLComponents`; scheme `https`; host exactly the environment's web host; no
   port, user or password; no query.
2. Path is `/@` + a handle that passes auth §6.4 rules 1 to 3 after lowercasing.
3. Fragment: `&`-separated `name=value` pairs. `k` and `n` at most once each (a repeat makes it
   not a Plain code); each, when present, exactly 22 characters of `[A-Za-z0-9_-]` that decode
   to 16 bytes. Unknown names are ignored. A missing `k` is allowed (handle-only, never
   verified); an `n` without `k` is ignored.

### Rendering [app]

- `CIQRCodeGenerator`, correction level **Q**. At 96 to 100 bytes that is version 8, 49 × 49
  modules; with the 4-module quiet zone, 57 × 57.
- **No mark inside the code.** Versions 7 and up place an alignment pattern at the center
  (version 8: at rows and columns 6, 24, 42), which a center logo covers and which scanners use
  for perspective. The Plain mark sits beside the code on the card instead.
- Square modules, `Palette.ink` light value (`0A2133`) on Brand paper (`FFF6E6`), always: the
  card's back stays light in dark mode, since some scanners fail on light-on-dark. No gradients,
  dots or rounding.
- Each module is a whole number of pixels: `modulePx = floor(sidePx / 57)`, drawn with
  nearest-neighbor scaling (`magnificationFilter = .nearest`). Never blurred by scaling.
- Rendered off the main thread on the utility queue when the Passport screen appears, cached per
  (handle, `k`, `n`, pixel size).

## 5. Flows

### 5.1 Ben shows his code

1. Ben opens his Passport (or **My Code**, section 6.4) and taps the card. It flips to the back.
2. The first time the back shows in that presentation, the phone makes `n` and the QR. The same
   `n` stays for the rest of the presentation (flipping back and forth keeps it).
3. **Live codes.** The phone keeps each `n` in memory only, with the time its presentation
   ended (or "on screen"). An `n` is live while on screen and for 10 minutes after
   (`FixedChoices.metCodeLife`). At most 4 live (`metCodesMax`); a fifth drops the oldest. A
   match consumes it. Sign-out and a process exit drop them all.

### 5.2 Ana scans in Plain

1. Scan a Code (Passport, Add a Friend, the picker's field glyph, Person info's Verify). Camera
   permission: section 7.
2. The scanner reads codes in its viewfinder only (`rectOfInterest`). For each distinct string,
   once per scanner session:
   - Not a Plain code: "Not a Plain code." under the viewfinder for 2 s, `nothingThere`. Plain
     does not open other links here; the system camera already does that.
   - Ana's own handle: "That's your code.", `nothingThere`.
   - Otherwise the viewfinder outline snaps to the code and the **found card** rises at once
     with the handle (section 6.5); the camera pauses.
3. **Check** (one at a time, off the main thread; 10 s bound, `scanCheckTimeout`):
   `GET /v1/handles/{handle}` → account id, then the device list (cached pins first):

| Case | Found card shows | Haptic |
|---|---|---|
| Not a contact, list's key fingerprint = `k` | Seal, **Add** | `success` |
| Not a contact, no `k` in the code | No seal, **Add** | `success` |
| Contact pinned `tofu`, pin matches `k` | Seal, **Message**. The pin becomes `verified` at once (it only confirms the key in use) | `success` |
| Contact already `verified`, matches | Seal, **Message** | `success` |
| Contact `changed`, the candidate key matches `k` | Seal, "Ben's identity changed." over **Accept**. Accept pins the candidate as `verified` | `success` |
| `k` matches neither the server's key nor any pin | "This code doesn't match @ben." No button. Nothing pinned or changed | `failed` |
| Handle not found (404) | "This code no longer works." | `failed` |
| Blocked by Ana | "You blocked @ben." over **Unblock** | `success` (the check ended a wait) |
| Offline / server unreachable / 429 | "You're offline." / "Messages can't be reached right now." / "Try again later.", with **Try Again** | `failed` |

   While checking, the seal's slot is empty and the button disabled; after 1 s the slot reads
   "Checking…" (`FixedChoices.slowLineDelay`, the invite mint's pattern).
4. **Add.** Pins Ben (`verified` when `k` matched), creates the DM (protocol §4 commit) and, when
   the code carried `n`, sends `met` (section 5.4) as the DM's first bundle. The scanner closes
   and the conversation opens with the keyboard up. No haptic (the result is on screen).
   Ana's typed messages wait for Ben's accept as any request's do ("Waiting for Ben to accept."),
   because `met` is the request's one message.
5. Dismissing the found card (swipe down, or a tap on the camera above it) resumes scanning.
   Done closes the scanner.

### 5.3 A link arrives instead (system camera, AirDrop, a message)

Plain loads a URL of its own web host that is a Plain code (section 4), or opens
`plainbrowser://add/<handle>#k=…&n=…` (from the `/@` page's Open in Plain):

- Signed in: the **found card** opens alone (no camera) over the current window, with the same
  check and buttons (section 5.2 step 3), minus the seal (section 3: a link never verifies).
- Signed out: the Passport screen first; the code is kept in memory as the pending intent
  (placement §5) and the found card opens after sign-in.
- `n` still travels: Add sends `met` with it, so Ben's phone can verify Ana.

### 5.4 `met`, and Ben's moment

- **Body** (protocol §9): `{"t": "met", "n": "<22 base64url>"}`. Class `message` (1), `notify`
  `none`, so it never pushes or counts toward the badge. Sent only on Add, only when the code
  carried `n`, at most once per DM. It renders as no bubble; a request's preview reads
  "Scanned your code."
- **Ben's phone [recipient]:** on opening a `met`, if `n` equals a live code (section 5.1), the
  code is consumed and:

| Ben's state with Ana | Shown under Ben's card (if the code view is on screen), else on the request row | Tap |
|---|---|---|
| A new request | "@ana scanned your code." with **Add** and **Not Now** | Add: accepts the request (`POST …/accept`) and pins Ana `verified`; the conversation opens. Not Now: the row leaves; the request stays as an ordinary request, `tofu` |
| Ana is a contact, `tofu` or `verified` | "@ana scanned your code." with the seal and **Message** | The pin is already `verified` (the match confirms the key in use) |
| Ana is `changed` | "@ana scanned your code." with **Accept** | Accept pins the candidate `verified` |
| Blocked | Nothing. Blocked people's messages never arrive (api §8) | — |

  No match (expired, used, another device of Ben's): an ordinary request, no row on the card.
- Ben's haptic: `success`, with the row (Ben was waiting for a scan, and the outcome came from
  elsewhere).

### 5.5 Someone without Plain

| Step | What happens |
|---|---|
| Ben (no Plain) points his Camera app at Ana's card | iOS offers `plainbrowser.com`. The `/@ana` page shows "@ana", **Get Plain**, "Then come back here and tap Open in Plain.", **Open in Plain** (share-plain §4.3) |
| After install, Open in Plain | `plainbrowser://add/ana#k=…&n=…`. Sign-up (the alpha needs an invite code), then the found card. `n` has usually expired by then: an ordinary request |
| Alpha, in person | Ana taps Invite a Friend; its share sheet's AirDrop hands Ben the invite on the spot |

## 6. The UI

Materials and type are Plain's: paper sheets with pinned headers, paper cards with the card
hairline (`Palette.cardEdge`), glass only on the controls that float over the camera,
New York for the handle on the card (the intro's headline face), system text styles elsewhere,
`Spacing` and `Radius` tokens, Lagoon (`Palette.accent`) the only accent.

### 6.1 The Passport card

| Property | Value |
|---|---|
| Shape | ID-1 ratio, 1.586 : 1, landscape; continuous corners, radius 16 pt (scaled with the card: 4.5 % of width) |
| Width | min(container width − 2 × `Spacing.xl`, 400 pt) |
| Front | Plan §7 (mark, `@handle`, "Member since December 2026", "No. 004213", tilt sheen). Theme follows Appearance |
| Back | Always Brand paper. Leading: the QR square, side = card height − 2 × `Spacing.l`, inset `Spacing.l`. Trailing column, top to bottom: the Plain mark (24 pt), then `@handle` in New York semibold, title 3, ink, one line, shrinking to 0.7 before truncating. No other words |
| Edge | `Palette.cardEdge` hairline, `Stroke.hairline`; the floating shadow of paper cards |

Sizes on the matrix's quick screens (pt; QR px per module in brackets):

| Screen | Container | Card | QR side |
|---|---|---|---|
| `17` (402 × 874, @3x) | 402 | 354 × 223 | 190 (10 px) |
| `se` (375 × 667, @2x) | 375 | 327 × 206 | 174 → 171 (6 px) |
| `duo-outer` (466 × 678) | 466 | 400 × 252 | 220 → 209 (11 px at @3x) |
| `duo-inner` (950 × 668), Messages in the side pane | pane width | min(pane − 48, 400) | as above |
| `ipad-mini` (744 × 1133, @2x) | side pane or sheet | ≤ 400 × 252 | 220 → 218 (7 px) |

(Duo outer and inner scale factors are assumed @3x; the matrix run confirms.)

**Flip.** A rotation about the card's vertical axis, perspective `m34 = −1/1000`, each face
single-sided, faces swapping at 90°.

| Trigger | Motion | Haptic |
|---|---|---|
| Tap | `Motion.passportFlip` = `Spring(duration: 0.32, bounce: 0)` | none (the result is on screen) |
| Horizontal drag | Angle tracks the finger 1:1 (`MotionTracking`'s tracking): 180° per card width. Release past 90°, or faster than 600 pt/s toward the other face, commits; else returns. Settle: `Spring(duration: 0.32, bounce: flicked ? 0.1 : 0)` with the release velocity (the `sidePaneSettle` pattern) | `threshold` crossing 90°, `selection` back over it (`ThresholdLatch`, 10 pt hysteresis on the arc) |
| Reduce Motion | `Motion.crossfade` of the faces, 0.2 s, no rotation; drag does nothing (tap only) | none |

The tilt sheen fades out over the first 90° and stays off on the back (glare over a code hurts
scanning); `CMMotionManager` stops while the back shows.

### 6.2 The Passport screen

```
┌────────────────────────────────────┐
│ Passport                      Done │  pinned header (sheetTitle)
│ ┌────────────────────────────────┐ │
│ │ ▓▓▓▓▓▓▓▓▓▓▓      ✻             │ │  the card (back shown)
│ │ ▓▓  QR  ▓▓▓      @ben          │ │
│ │ ▓▓▓▓▓▓▓▓▓▓▓                    │ │
│ └────────────────────────────────┘ │
│ ┌────────────────────────────────┐ │  Ben's moment (section 5.4),
│ │ ⓐ  @ana scanned your code.     │ │  only after a match
│ │            Not Now     Add     │ │
│ └────────────────────────────────┘ │
│  Scan a Code                     › │  grouped rows (plan §7.6)
│  Share My Link                     │
│  …                                 │
```

- The card sits `Spacing.l` under the header, centered.
- **Ben's row:** a paper card under the passport card, `Spacing.m` below it, the card's width.
  Leading: Ana's letter on the lifted tile (the site-icon tile with New York letter, 44 pt;
  her avatar replaces it if a `profile` already arrived). Text: body. Buttons: plain accent text,
  Add in semibold, trailing; each a 44 pt target. It rises from 12 pt below with
  `Motion.reflow` (snappy 0.3) and fades in; the rows under it move down in the same animation.
  Reduce Motion: crossfade. VoiceOver: posts an announcement "@ana scanned your code." and moves
  focus to the row.

### 6.3 The scanner

Phones and compact windows: full screen. Regular width (Duo inner, iPad): a form sheet, 540 ×
620 pt, the camera filling it.

```
┌────────────────────────────────────┐
│                          ( Done )  │  glass capsule, trailing, 16 pt in
│░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░│
│░░░░░░╭──────────────────────╮░░░░░░│
│░░░░░░│                      │░░░░░░│  the viewfinder: clear camera
│░░░░░░│                      │░░░░░░│  outside it: Palette.galleryDim
│░░░░░░╰──────────────────────╯░░░░░░│
│░░░░░░░░░ Not a Plain code. ░░░░░░░░│  transient line, only when needed
│░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░│
│             ( ⌗ My Code )          │  glass capsule, centered
└────────────────────────────────────┘
```

| Element | Value |
|---|---|
| Camera | Back wide-angle camera, `AVCaptureSession` preset `.hd1280x720`, aspect fill, rotated by `AVCaptureDevice.RotationCoordinator` (never the device's orientation) |
| Viewfinder | Square, side = min(width − 96, height × 0.42, 300) pt, centered horizontally, its center at 42 % of the height. Continuous corners, radius 26 pt (the inset-grouped radius). Outline 1.5 pt (`Stroke.onScreen`) in Brand paper. Outside: `Palette.galleryDim` |
| Done | Glass capsule (`Glass`, interactive), "Done" semibold, trailing top corner 16 pt in from the safe area, 44 pt tall |
| My Code | Glass capsule, `qrcode` + "My Code", centered, `Spacing.xl` above the bottom safe area, 44 pt tall. Opens the code view (6.4) over the scanner; closing it returns here |
| Line | Footnote, Brand paper on the dim, centered `Spacing.m` under the viewfinder; fades in `Motion.quick`, out after 2 s |
| No torch, no zoom | The codes are on lit screens; a torch adds glare |

Sizes: `17` viewfinder 300 pt; `se` 279; `duo-outer` 285 (height-bound: 678 × 0.42); `duo-inner`
and `ipad-mini` form sheet 260.

**Found.** The outline animates from the square to the code's detected quad (its bounding box,
plus 8 pt) with `Motion.quick`; the preview freezes on that frame (the session stops on its own
queue). Reduce Motion: no snap; the outline turns accent in a crossfade.

### 6.4 The code view (My Code)

The Passport card alone on a paper sheet, back up, header "My Code" with Done, medium detent
on phones, a popover-sized sheet on regular widths. Same card, same `n` rules, same Ben's row.

### 6.5 The found card

A paper sheet rising over the frozen camera (compact) or inside the form sheet (regular), sized
to content, with the grabber. Its rise is the page sheet's (`Motion.popoverOpen`, spring 0.28,
no bounce), from the bottom edge.

```
┌────────────────────────────────────┐
│                ───                 │
│   ┌────────────────────────────┐   │
│   │ ✻                          │   │  the Passport front, small:
│   │                            │   │  width min(sheet − 48, 320)
│   │ @ben  ✓seal                │   │  no member line (not on the wire)
│   └────────────────────────────┘   │
│   ┌────────────────────────────┐   │
│   │            Add             │   │  the sheet's main button
│   └────────────────────────────┘   │
└────────────────────────────────────┘
```

- The mini card: the front's look (mark, `@handle` in New York), its theme, no sheen (it is not
  the user's own card). The seal slot is reserved from the first frame, so nothing reflows.
- The seal appears with the symbol's own `.bounce` effect (placement §9 already uses symbol
  effects) and `success`. Under Reduce Motion it fades in.
- The button: full width minus `Spacing.xl` each side, the system's bordered-prominent button
  in the accent at the large control size: the same filled button as the error page's Try Again
  (`PageStateView`) and the summary's actions (`SummaryView`). Its title follows section
  5.2's table. Failure lines replace the button with one footnote line and, where listed, a
  plain accent button.
- VoiceOver: on appear, focus moves to the card, read as "@ben, verified" (or "@ben"), then
  the button. While checking: "Checking". Large text: the sheet grows and scrolls; the mini
  card keeps its size.

### 6.6 Where it lives

| Place | What is added | Why it earns the place |
|---|---|---|
| Passport | The card's back (exists in the plan) and the row **Scan a Code** (exists in the plan) | The card is the code |
| Add a Friend sheet | Two captioned tiles on top, the page sheet's tile style: **Scan a Code** (`qrcode.viewfinder`) and **My Code** (`qrcode`); then Share My Link / Invite a Friend and the handle field (share-plain §2) | In person, one person scans and the other shows; both are one tap from the sheet friends use |
| New-message picker | `qrcode.viewfinder` at the trailing end of the empty search field, as the address field shows the microphone while empty; gone once typed in | Scanning is another way to pick a person, on the thing being done |
| Person info, unverified | Row **Verify** | Verifying is about this person |
| A device with no back camera (an iPhone app on a Mac) | Scan a Code, the tile and the glyph are left out; My Code stays | A control that can't work does not show |

Nothing else: no prompt, tip, badge or toast invites anyone to scan.

### 6.7 Verify from person info

Verify opens the same scanner. A code for anyone other than this person shows the found card for
that person as usual, so nothing special is needed. Compare Numbers (the safety number, protocol
§13) stays where placement §5 puts it, under the identity-changed row's Verify.

### 6.8 Motion inventory

| Moment | Motion | Haptic | Reduce Motion |
|---|---|---|---|
| Flip by tap | `Motion.passportFlip`, spring 0.32, bounce 0 (new constant) | none | 0.2 s crossfade |
| Flip by drag | tracking, then spring 0.32, bounce 0.1 only when flicked | `threshold` / `selection` at 90° | tap only |
| Sheen | fades with the flip's first half | — | off (plan §7.8) |
| Scanner opens | full-screen cover / form sheet, system presentation; the camera layer fades in over 0.2 s once the first frame arrives (black until then) | none | the same |
| Not a Plain code / your own code | line fades in `Motion.quick`, out after 2 s | `nothingThere` | the same |
| Found: outline snaps to the code | `Motion.quick` (snappy 0.15) | — | accent crossfade |
| Found card rises | `Motion.popoverOpen` (0.28, no bounce) | — | crossfade |
| Check ends: seal | symbol bounce | `success` (or `failed`) | fade |
| Add → conversation | scanner leaves with the system dismissal; the conversation pushes | none | system |
| Ben's row | `Motion.reflow` rise, rows below make room | `success` | crossfade |

The only new constant is `Motion.passportFlip`, inside the vocabulary's 0.32 to 0.42 spring
range and at the motion audit's shorter end (`docs/research/motion-audit.md`).

### 6.9 Reduce Transparency, Increase Contrast, dark

- Glass capsules over the camera: the system swaps them for an opaque material (`Glass`).
- Paper sheets and cards are opaque already; the Paper texture goes flat as everywhere.
- The card's back is light in every mode. The rest follows Appearance.
- Increase Contrast: the viewfinder outline goes to 2 pt and the dim to 0.55.

### 6.10 Fold, rotate, resize

| Event | Rule |
|---|---|
| Fold or unfold while scanning | The scanner keeps running and lays out again (full screen ↔ form sheet); the session is not restarted. Mid-animation, it cuts to the end state (placement §5) |
| Fold or unfold with the found card up | It stays, laid out again; the check continues |
| Rotation | Preview via the rotation coordinator; layout from bounds |
| iPad Split View or Slide Over | The camera can be interrupted (below) |

## 7. Permissions

Plain's rules (`docs/research/permissions-states.md`, `docs/ui-reference.md` "Switched-off
features"): never at launch, never in the intro; iOS's prompt appears at the moment of a tap the
user chose; no screen before it; nothing right after a no; later, one line where it happened, with
Settings; never an alert, never a repeated nag.

### 7.1 Camera (the only permission this feature uses)

| Item | Rule |
|---|---|
| Info.plist | `NSCameraUsageDescription`, one string for the whole app. Today: "Websites you allow can use the camera, for video calls and photos." New: **"Websites you allow can use the camera for calls and photos. Plain also uses it to scan a friend's code in Messages."** |
| When the prompt appears | The tap on Scan a Code (any of its four places) while the status is `.notDetermined`: the scanner opens (black, controls shown) and calls `AVCaptureDevice.requestAccess(for: .video)` at once. iOS's prompt shows over it. Never at launch, never in the intro, never from My Code |
| Pre-prompt | None. Plain has no pre-prompt pattern |
| Allowed in the prompt | The session starts; the first frame fades in |
| Denied in the prompt | The scanner closes. Nothing more (the user just chose) |
| Denied, later tap | The scanner does not open. Toast "Camera is off for Plain" with **Settings** (opens Plain's page in the Settings app), every time, since it is the user's own action (the Save Image rule). VoiceOver reads the toast |
| Restricted (Screen Time, profile) | Toast "Camera is restricted", no button |
| Revoked while scanning | iOS ends Plain's process (`permissions-states.md`); it reopens on its last state, scanner closed |
| Interrupted (`AVCaptureSession.InterruptionReason`) | The viewfinder dims fully and one line replaces the hint: `videoDeviceNotAvailableWithMultipleForegroundApps` "Open Plain full screen to scan."; `videoDeviceInUseByAnotherClient` "The camera is in use by another app."; `videoDeviceNotAvailableDueToSystemPressure` "The camera is too warm right now."; other reasons "The camera isn't available right now." The session resumes by itself when the interruption ends |
| No back camera | The controls are left out (6.6) |
| Re-asking | iOS shows the prompt once per install. Plain never calls `requestAccess` again after a decision; it reads `AVCaptureDevice.authorizationStatus(for: .video)` (through `SystemAccessMonitor`, off the main thread, after the first frame and on every return) |
| Site Settings | Unchanged: websites' camera rows already say "Off in Settings" |
| App Review | 5.1.1(ii): the string "clearly and completely" names both uses, websites and scanning. 5.1.1(iii): only the camera, only for the task; Share My Link (a share sheet) is the no-permission alternative. 5.1.1(iv): nothing is withheld on a no: Share My Link, handle search and My Code all work without the camera |

### 7.2 Permissions considered and not used

Written so a later change starts from facts. None of these keys are added.

| Technology | Info.plist | When iOS would prompt | States and what Plain could show | Simulator |
|---|---|---|---|---|
| Core Bluetooth | `NSBluetoothAlwaysUsageDescription` ("Plain uses Bluetooth to find a friend's phone when you both open Nearby.") | On creating any `CBManager`, so the manager could be made only on the user's tap | `CBManager.authorization`: `.notDetermined`, `.denied`, `.restricted`, `.allowedAlways`; plus `CBManagerState.poweredOff` (Bluetooth off for the phone; iOS shows its own alert unless suppressed) | No Bluetooth and no `simctl privacy` service: device only |
| MultipeerConnectivity | `NSLocalNetworkUsageDescription` (Plain already has one, worded for pages; it would need to cover both uses) and `NSBonjourServices` = `_plain-add._tcp`, `_plain-add._udp` | On the first browse or advertise | **No API reports the state.** A denial shows only as a browser that never finds anyone, so Plain could not show an honest "off" line. This alone fails Plain's rule | Not asked on the simulator; device only |
| Nearby Interaction | `NSNearbyInteractionUsageDescription` | On the first `NISession.run`, once per install | Denied: the session is invalidated with `NIError.userDidNotAllow`. Needs a token exchange over one of the above first | No UWB on the simulator; device only |

### 7.3 Testing the states

| State | Simulator | Device |
|---|---|---|
| Camera not determined, allowed, denied, restricted | `xcrun simctl privacy` has **no camera service** (it lists calendar, contacts, location, photos, media-library, microphone, motion, reminders, siri). The existing `-PlainSystemAccess` launch argument stands in for the camera status, as the site-camera tests do, and the scanner's frame source is injected (section 12) | The real prompt, the denial, the Settings round trip, Screen Time restriction |
| Revoked while scanning | Not possible | Settings → Plain → Camera off while the scanner is up: Plain ends and reopens |
| Interruptions | Injected through the same seam | iPad Split View; another app holding the camera |
| Reset between runs | `xcrun simctl privacy <sim> reset all <bundle id>` for the services it knows; `-PlainSystemAccess` for the camera | Delete and reinstall, or Settings → General → Transfer or Reset → Reset Location & Privacy |

## 8. Strings

Concise-text rule: each answers a need; motion and symbols carry the rest.

| Text | Where | Need | Symbol or motion | Final |
|---|---|---|---|---|
| Scan a Code | Passport row, Add a Friend tile; VoiceOver for the picker glyph | The action | `qrcode.viewfinder` | as written |
| My Code | Add a Friend tile, scanner capsule, sheet title | Show yours | `qrcode` | as written |
| Done | scanner, My Code | Leave | — | as written |
| Not a Plain code. | scanner | Why nothing happened | `nothingThere` | as written |
| That's your code. | scanner | Same | `nothingThere` | as written |
| Checking… | found card, after 1 s | Wait | — | as written |
| Verified | found card (VoiceOver), header (VoiceOver), person info row | The key is the person's own | `checkmark.seal.fill` | as written; value "In Person" |
| Checked in person: messages reach only Ben's devices. | person info footer | What verified means | — | as written (the person's name or handle) |
| Verify | person info, unverified | Act | — | as written |
| Add / Message / Accept | found card, Ben's row | The next step | — | as written |
| Not Now | Ben's row | Decline for now | — | as written |
| Ben's identity changed. | found card | Why Accept | — | placement §5's wording |
| This code doesn't match @ben. | found card | A refusal with a reason | `failed` | as written |
| This code no longer works. | found card | Same | `failed` | as written |
| You blocked @ben. · Unblock | found card | Same, and the way out | — | placement §5's wording |
| You're offline. / Messages can't be reached right now. / Try again later. · Try Again | found card | Why, and retry | `failed` | existing wording |
| @ana scanned your code. | Ben's row | Who, and why now | `success` | as written |
| Scanned your code. | request preview | What the request is | — | as written |
| Camera is off for Plain · Settings / Camera is restricted | toast | Blocked by a switch | — | existing wording |
| Open Plain full screen to scan. / The camera is in use by another app. / The camera is too warm right now. / The camera isn't available right now. | scanner | Why the camera stopped | — | as written |
| Camera purpose string | iOS prompt | Why | — | section 7.1 |
| **Cut** | — | — | — | "Point your camera at a code", "Scan to add me", "Hold steady", "Added!", "Verified successfully", "Safety number", "fingerprint", "key" |

## 9. Failure handling and accepted limits

| Failure | Handling |
|---|---|
| Check takes over 10 s | Ends as "Messages can't be reached right now." with Try Again; the scanner stays paused until the card is dismissed |
| Two codes in view | The first one decoded wins; the rest are ignored until the card is dismissed |
| The same unreadable or foreign code held in view | Its line and haptic once per scanner session (the string is remembered) |
| Handle lookups | At most one per distinct handle per scanner session; the API's 60 an hour applies. Over it: "Try again later." |
| Add fails (DM commit refused, `not_allowed`) | "Couldn't add @ben." (api's wording) with Try Again; nothing pinned |
| `met` send fails | Ordinary outbox rules (it is a message); Ben may then see an ordinary request |
| `met` with a used or expired `n` | Ordinary request, `tofu`; no row on Ben's card |
| Ben's app killed while showing the code | Live codes are lost; Ana's `met` becomes an ordinary request |
| A screenshot of Ben's back is posted | Anyone can send `met` with that `n` for 10 minutes. Ben sees their handle and decides; the first match consumes it |
| Someone photographs Ben's screen from a distance and controls the server | They could race Ana's `met`. Ben sees a handle that is not Ana's. Accepted: Plain's threat model puts the server outside, not the room |
| Verified on one device only | Accepted for v1 (section 3) |
| Alpha: a friend without Plain can't sign up from the code alone | Accepted while the invite gate is on: Invite a Friend (AirDrop in person) is the way in |
| AirDrop's hold-together, or an AirDropped link opening in Plain | Unverified; device proofs D4, D5. If either fails, Share My Link still works by tapping a person in the sheet |

## 10. Limits and fixed choices

Each goes in `FixedChoices.swift` with its reason.

| Name | Value | Why |
|---|---|---|
| `metCodeLife` | 600 s after the code view closes | Long enough for a slow check or a signal gap; short enough that a posted screenshot dies soon |
| `metCodesMax` | 4 | A person rarely shows more than a few in ten minutes; bounds memory and exposure |
| `qrCorrectionLevel` | `"Q"` | 25 % recovery for screen glare and scratched protectors, at version 8 |
| `qrQuietZoneModules` | 4 | The QR standard's quiet zone |
| `scanCheckTimeout` | 10 s | The invite mint's bound |
| `slowLineDelay` | 1 s | "Checking…" only when the wait is noticeable (share-plain's pattern) |
| `scanLineDuration` | 2 s | Long enough to read four words |
| `passportCardMaxWidth` | 400 pt | The Duo's outer screen at full width; larger looks like a poster |

## 11. Signposts and performance

| Signpost | Kind | Span | Budget (device, p50) |
|---|---|---|---|
| `scanner.open` | interval | tap on Scan a Code → first camera frame shown | ≤ 450 ms (permission already granted) |
| `scanner.found` | interval | metadata callback → found card's first frame | ≤ 50 ms |
| `scanner.check` | interval | found → verdict (network) | reported, no budget (network) |
| `passport.flip` | interval | tap → flip at rest | ≤ 360 ms |
| `passport.codeRender` | interval | QR render off the main thread | ≤ 30 ms, never on the main thread |
| `met.matched` | event | Ben's phone matched an `n` | — |

Rules: `AVCaptureSession` configuration, `startRunning` and `stopRunning` run on the scanner's
own serial queue; the metadata delegate runs there too, parses there, and hops to the main
thread only to update UI. Nothing in this feature runs at launch. The camera stops whenever the
scanner is covered (found card, My Code), the app leaves the foreground, or the scanner closes.
`perf/budgets.json` gains `scanner.open` and `passport.flip` once the device numbers exist.

## 12. Tests and proofs

### Simulator (automated)

- **Code tests (unit):** builder and parser: both hosts, every rule of section 4 (wrong scheme,
  host, port, user, query, path, handle rules, upper case, `k`/`n` lengths and alphabets,
  duplicates, unknown names, missing `k`, `n` without `k`), the 96- and 100-byte maxima.
- **QR round trip (unit):** render every handle length 3 to 20, with and without `n`, at each
  matrix screen's pixel size; decode with Vision (`VNDetectBarcodesRequest`, which runs on the
  simulator); the decoded string equals the input; module size is whole pixels; version is 8.
- **Live codes (unit):** life, cap of 4, single use, memory only, cleared on sign-out.
- **Check table (unit):** every row of section 5.2 step 3 and section 5.4 against a fake
  lookup and pin store; nothing pinned on a refusal; `verified` only from an in-app scan or a
  matched `n`.
- **`met` body (unit + fixture):** JSON fixture in `docs/messages-fixtures/`; class 1, `notify`
  0; a second `met` in the DM is not sent.
- **UI tests** with `-PlainScanFixture <png>` (an injected frame source feeding images to the
  same metadata path) and `-PlainSystemAccess` for camera states: found → Add → conversation;
  not a Plain code; own code; mismatch; each camera state's toast; Ben's row via an injected
  `met`; the haptic recorder (`-PlainHapticLog`) for each moment of 6.8.
- **Matrix:** `scripts/matrix.sh --quick` rows `17`, `se`, `duo-outer`, `duo-inner`,
  `ipad-mini` for the Passport screen (front, back, Ben's row), Add a Friend, the scanner (with a
  fixture frame), the found card; plus `17-motion`, `se-ax3`, `17-dark`, `17-contrast` from the
  full set. The lead reads the contact sheets.

### Device proofs (two phones; the lead runs them in the owner's at-home session)

| # | Proof | Pass |
|---|---|---|
| D1 | Scan latency: Duo scanning a 17's card, and an SE's card, at arm's length, in daylight, dim room, screen brightness 30 % | Found in under 1 s from the code entering the viewfinder, every case |
| D2 | Angles and glare: 0°, 30°, 45°; a matte protector | Decodes at ≤ 45° |
| D3 | The system Camera app on a phone with Plain as default browser | The banner opens the link in Plain, and the found card shows |
| D4 | AirDrop of Share My Link to a nearby phone with Plain as default | The receiver lands in Plain's found card |
| D5 | Holding two phones together with Plain's share sheet open | AirDrop starts (or record that it doesn't) |
| D6 | Camera prompt: first tap, deny, tap again (toast, Settings opens Plain's page), allow in Settings, scan | As section 7.1 |
| D7 | Revoke camera while scanning | Plain ends and reopens |
| D8 | iPad mini in Split View | "Open Plain full screen to scan."; resumes full screen |
| D9 | Duo fold and unfold mid-scan | Scanner keeps running, no restart flash |
| D10 | The mutual moment end to end against `dev`: Ana scans, Ben's row appears, Add on both | Both show the seal; `scanner.open`, `scanner.found` within budget |

## 13. Changes to other docs (one line each, for the lead)

- **Plan `messages.md` §7:** item 4 gains "the back is always light paper; the code carries the
  key fingerprint and a one-time number, so one scan verifies both people"; "Finding friends"
  gains "no radio methods (Bluetooth, local network, Nearby Interaction); Share My Link's
  AirDrop covers phones held together".
- **Plan §14:** add the device proofs D1, D3, D4, D10.
- **Placement §5:** "Add a friend" row: the Add a Friend sheet's Scan a Code and My Code tiles;
  the picker's empty-field scan glyph. **§8:** the camera row's trigger names all four places and
  the new purpose string. **§9:** add section 8's strings and 6.8's motion rows; "Friend added"
  plays `success` at the verdict, not after Add (one haptic per outcome).
- **Protocol §5 (Pinning):** "Scanning the Passport code pins as `verified`" becomes "a code
  scanned by Plain's own scanner pins `verified` when `k` matches; a link carrying `k` pins
  `tofu` to that key; a matched `met` pins its sender `verified` on Add or Accept".
- **Protocol §8:** matrix row `met`: class `message`, `notify` `none`.
- **Protocol §9:** body `met`: `n` (16 bytes, base64url); at most one per DM per sender; renders
  as no bubble.
- **Protocol §13:** the card's code carries `&n=` (16 random bytes, card only, single use,
  10 minutes).
- **Share-plain §4.3:** the `/@` script also carries a valid `n` (22 base64url characters) into
  `<scheme>://add/<handle>#k=…&n=…`.
- **API:** none. **Auth:** none. **Server:** none (the page change above is a template string).
- **`Plain/Info.plist`:** the camera string of section 7.1.
- **`docs/research/permissions-states.md`:** a camera row for Scan a Code.
- **`docs/research/haptics.md` and its checklist:** rows for flip threshold, found `success`
  and `failed`, scanner `nothingThere`, Ben's row `success`.
- **`DesignSystem/Motion.swift`:** `passportFlip`.

## 14. Open questions for the owner

None. Radio methods are left out on purpose (section 2); the owner can ask for them later, and
the code and `met` carry over.

## 15. Review history

- Draft 1, 2026-12-04: written. Codex rounds below.
