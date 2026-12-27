> **Live status was dropped by the owner on 2026-12-18 (21:35).** Plain makes no server calls for
> packages and shows no status. Tapping a code or a saved package opens the carrier's own tracking
> page in a new tab with the code filled in (Plain's own carrier templates); a carrier with no such
> link opens its tracking page and copies the code (D3). Sections below on live status, the
> status server and the status display are history, not plan.

# Tracking codes: research and v1 design

Status: plan only, 2026-12-18. No code. Owner's idea, cleaned up: share package tracking codes in
Messages; Plain finds them by itself; a tap opens tracking in a new tab; one obvious control saves
a code, changing state once saved; saved codes get a name and live in their own place, outside the
chat, where each one shows every thread that mentioned it, one tap from it. The page sheet (More)
offers the same on a page that has a code.

Sources are linked inline. **UNVERIFIED** marks what no source confirmed. "Inference" marks a
conclusion drawn from sources, not stated by them.

## 0. The answer in brief

- **Find codes on the phone with Apple's `DataDetector` (iOS 26+), then filter with Plain's own
  checksum rules** (MIT data from `jkeen/tracking_number_data`). Apple gives the carrier; Plain's
  rules drop the plain number runs that look like codes, and add the Spanish-market formats Apple
  may miss.
- **A tap opens the carrier's own page in a new tab**, built by Plain from the carrier and the
  code. Never Apple's `trackingshipment.apple.com` redirect, never a neutral tracker (both
  checked carry ad trackers).
- **The bubble gets a package strip**: carrier and code, with a `shippingbox` button that fills
  in the accent once saved. Saving asks for a name in a small card that hangs on the button.
- **Saved codes are a new place, Packages**, beside Reading List and Favorites in More's places.
  It shows only once something is saved. Each package opens a detail with "Mentioned In": every
  chat message that has the code, found by a local index on the phone (E2EE: the server can't
  search).
- **On a page**, More gets a "Save Package" row when the page's address or text holds a code.
- **Sync:** saved packages are browser data, synced by iCloud like the reading list (encrypted
  fields). Mentions are never synced; each device builds them from its own messages, which the
  history log already brings to every device.
- **Live status, notifications and Live Activities: later.** Each needs Plain's server to hold
  carrier keys and see the codes. v1 makes no network call of its own.

## 1. Recognition on iOS

### 1.1 What Apple offers

| API | Since | Finds parcels? | Returns | Notes |
|---|---|---|---|---|
| `DataDetector` (Swift, DataDetection) | iOS 26 | Yes: `.shipmentTrackingNumber` | `range`, `SemanticDetails.ShipmentTrackingNumber` with `carrier: String`, `trackingNumber: String`, `trackingURL: URL?`; `preferredHighlightStyle` | Runs on any `StringProtocol` with `dataDetectorMatches(_:options:)`; `Options` take language and region hints ([DataDetector](https://developer.apple.com/documentation/datadetection/datadetector), [ShipmentTrackingNumber](https://developer.apple.com/documentation/datadetection/datadetector/match/semanticdetails/shipmenttrackingnumber), [Options](https://developer.apple.com/documentation/datadetection/datadetector/options)) |
| `DDMatchShipmentTrackingNumber` | iOS 15 | Yes | `carrier`, `trackingNumber`; no URL | Reached only through `UIPasteboard.detectedValues(for:)` ([DataDetection](https://developer.apple.com/documentation/datadetection), [DetectionPattern](https://developer.apple.com/documentation/uikit/uipasteboard/detectionpattern)) |
| `NSDataDetector` | iOS 4 | **No** | `.transitInformation` is flights only (`airline`, `flight` keys) | Plain uses it for web links today ([NSDataDetector](https://developer.apple.com/documentation/foundation/nsdatadetector), [airline key](https://developer.apple.com/documentation/foundation/nstextcheckingkey/airline)) |
| `UIDataDetectorTypes.shipmentTrackingNumber` | iOS 10 | Yes, in `UITextView` | A system link and menu | Plain's bubbles are `UILabel` + TextKit hit tests, not `UITextView` ([doc](https://developer.apple.com/documentation/uikit/uidatadetectortypes/shipmenttrackingnumber)) |
| `WKDataDetectorTypes.trackingNumber` | iOS 10 | Yes, in pages | System links | Plain leaves it out on purpose (§6.4) ([doc](https://developer.apple.com/documentation/webkit/wkdatadetectortypes/trackingnumber)) |
| `UITextItem` actions | iOS 17 | n/a | Replace a text item's tap and menu | Content is only `.link`, `.textAttachment`, `.tag` ([UITextItem](https://developer.apple.com/documentation/uikit/uitextitem)) |

**What Apple does on a tap today.** Messages, Mail and Safari underline a detected code and offer
"Track Shipment" ([TechRepublic](https://www.techrepublic.com/article/how-to-use-the-built-in-flight-and-package-tracking-features-in-ios-15/)).
In Messages on iOS 26 the link was `https://trackingshipment.apple.com/?Company=USPS&Locale=&TrackingNumber=…`:
the code goes to Apple first, which redirects to the carrier
([Michael Tsai, 2025-11-13](https://mjtsai.com/blog/2025/11/13/messages-app-violates-tracking-number-privacy/)).
Inference: `DataDetector.trackingURL` is likely the same redirect. **Plain never opens
`trackingURL`**; it builds the carrier's URL itself.

**Limits.**
- **On-device: UNVERIFIED.** Apple's pages don't say detection is local. Data detectors have
  worked offline for years, but the lane must prove it: detect with the network off (airplane
  mode on the simulator host) and watch for traffic with the network instrument.
- **Wrong carriers happen:** India Post numbers sent to DTDC with a bad URL
  ([Apple forums](https://developer.apple.com/forums/thread/840678)).
- **Coverage: UNVERIFIED.** Apple lists no carriers or regions. Correos, Estafeta and Mercado Libre
  are unknown. The lane tests real codes (§2.3 fixtures).
- **Cue words:** guides say detection works best after "Tracking Number" and covers major US
  carriers ([TechRepublic](https://www.techrepublic.com/article/how-to-use-the-built-in-flight-and-package-tracking-features-in-ios-15/)).
- **Cost: UNVERIFIED.** No published timing. The lane measures it per message on the measurer's
  queue (§6.1) and keeps a byte prefilter in front, as `MessageMentions.mightContainLink` does.

### 1.2 Wallet order tracking

Wallet tracks orders found in Mail, with Apple Intelligence, opt-in, Mail only, "on the customer's
device whenever possible"; merchant orders take priority
([Apple FAQ](https://support.apple.com/en-ca/guide/business/order-tracking-faq-abcbb713dd73/web),
[MacRumors](https://www.macrumors.com/how-to/ios-track-orders-apple-wallet/)). The Wallet Orders
API is for merchants: signed order packages plus a web service
([Wallet Orders](https://developer.apple.com/documentation/walletorders)). **UNVERIFIED** whether a
third-party app can add an order it does not own; it looks unlikely. Not a v1 path.

## 2. Formats, checksums, libraries

### 2.1 Formats

From `tracking_number_data`'s courier files
([repo](https://github.com/jkeen/tracking_number_data/tree/main/couriers)) unless noted.

| Carrier | Pattern | Check | Strength |
|---|---|---|---|
| UPS | `1Z` + 16 (18 total) | mod 10 | Strong |
| UPS waybill | `[AHJKTV]` + 9 digits + check | mod 10 | Medium |
| FedEx Express | 12 digits | weighted mod 11, mod 10 | Weak (digits only) |
| FedEx Ground | 15 digits | mod 10 | Weak |
| FedEx 96 / SSCC-18 / 34-digit | 22 / 18 / 34 digits | mod 10 / mod 11 | Weak to medium |
| USPS | 20 digits, or IMpb `92`–`95` + 20 (22), optional `420`+ZIP | mod 10 | Medium (prefix) |
| UPU S10 (every post) | 2 letters + 8 digits + check + country, e.g. `RB123456785US` | mod 11 | **Strong**: covers Correos (ES), Correos de México (MX), Correo Argentino (AR), Royal Mail international (GB) |
| DHL Express | 10–11 digits | mod 7 | Weak |
| DHL eCommerce | `GM`/`LX`/`RX`… + 10–39, or 14 digits | none | Weak |
| Amazon Logistics | `TB[ACM]` + 12 digits | none | Strong (prefix) |
| Canada Post | 16 digits | mod 10 | Weak |
| Correos Spain domestic | `PQ` + 21 alphanumeric (23) | none known | Medium; unofficial ([17track](https://www.17track.net/en/carrierlist/postal/19181-correos-spain)) |
| Estafeta | 22 alphanumeric guía, or 10 digits | none published | 22: medium; 10: weak, clashes with DHL ([Tiendanube](https://www.tiendanube.com/mx/blog/rastreo-de-guias)) |
| Mercado Envíos | "usually starts with ML" | none | **UNVERIFIED**; buyers track in their account ([ordertracker](https://www.ordertracker.com/es/transportistas/mercadolibre)) |
| Chilexpress | 10–12 digit OT | none | Weak ([ordertracker](https://www.ordertracker.com/es/transportistas/chilexpress)) |
| Andreani, OCA, Servientrega, Paquetexpress, DHL México | — | — | **UNVERIFIED**: no documented format found |

### 2.2 Libraries and license

- `jkeen/tracking_number_data` (data: patterns, checksums, URL templates) and the `tracking_number`
  Ruby gem: **MIT**, both updated in 2026 ([GitHub API](https://api.github.com/repos/jkeen/tracking_number_data)).
  MIT (Expat) is GPL-compatible, so it can ship in AGPL-3.0-only Plain with its notice kept
  ([FSF list](https://www.gnu.org/licenses/license-list.html#Expat); not refetched this session).
  Record it in `docs/decisions.md` when the data is bundled.
- `ts-tracking-number` (npm) bundles the same data; its license, the Python `tracking-numbers`
  license and any Swift port: **UNVERIFIED**.
- Recommendation: no dependency. Port the few rules v1 needs into `BrowserCore` as Swift (a few
  hundred lines with tests), crediting the MIT data. Plain's rule: every dependency needs a reason.

### 2.3 False positives

- A mod-10 check passes about 1 in 10 random digit runs, so phone, order, invoice and account
  numbers will match. That is why Plain left tracking numbers out of page detection
  (`EngineChoices.dataDetectorTypes`, docs/decisions.md, "Phone numbers and addresses in pages").
- **Rule for v1:**
  - **Strong** (letters or a fixed prefix and a check: UPS `1Z`, S10, Amazon `TB?`, USPS `92`–`95`
    IMpb with a valid check): recognized anywhere.
  - **Weak** (digits only, or no check): recognized only when Apple's `DataDetector` also matched
    the same range, **and** a cue word is in the same message (or, on a page, in the sample):
    "tracking", "track", "shipment", "package", "guía", "rastreo", "seguimiento", "envío",
    "paquete", "pedido". Words in `FixedChoices` with the reason.
  - Never a run that is also a phone number Plain's link detector or Apple's detector found.
- Fixtures: real-shaped codes per carrier (valid and one-digit-off), and the negatives that hurt:
  phone numbers in Spanish and US formats, order numbers, IBANs, card-like numbers, dates.

## 3. Where a code opens

| Option | Privacy | Verdict |
|---|---|---|
| Carrier's own page | The carrier already holds the package; one first-party request, under Plain's blocking | **v1 default** |
| Apple's redirect (`trackingshipment.apple.com`) | Apple sees every code tapped ([mjtsai](https://mjtsai.com/blog/2025/11/13/messages-app-violates-tracking-number-privacy/)) | Never |
| 17TRACK (`t.17track.net/en#nums=`) | Code after `#` (not sent in the request) but read by its script; Google Ads, Criteo, Amazon Ads trackers ([Ghostery](https://www.ghostery.com/whotracksme/websites/17track.net)); official policy not loadable, a mirror allows sharing for marketing (UNVERIFIED) | Not a default |
| Parcels (`parcelsapp.com/en/tracking/`) | AdSense, GA4; stores codes on its server ([policy](https://parcelsapp.com/en/privacy)) | Not a default |
| AfterShip (`aftership.com/track/`) | Policy UNVERIFIED | Not a default |

Carrier URL templates (from the repo; checked 2026-12-18 by HTTP status only; whether each page
fills the code in: **UNVERIFIED**, the lane checks each in Plain):

| Carrier | Template | Status seen |
|---|---|---|
| UPS | `https://www.ups.com/track?tracknum=%s` | 200 |
| USPS | `https://tools.usps.com/go/TrackConfirmAction?tLabels=%s` | 403 to a script (bot block) |
| FedEx | `https://www.fedex.com/fedextrack/?trknbr=%s` | 301 to `/wtrk/track/?trknbr=` |
| DHL | `https://www.dhl.com/…/tracking-express.html?submit=1&tracking-id=%s` | timed out |
| Canada Post | `…/track-reperage/en#/search?searchFor=%s` | 200 |
| Correos (ES) | `https://www.correos.es/es/es/herramientas/localizador/envios/detalle?tracking-number=%s` | 200 |
| Amazon | `https://track.amazon.com/tracking/%s` | 200 |
| Estafeta | `https://www.estafeta.com/rastrear-envio` | no parameter found |
| Mercado Libre | none public | — |

A carrier with no URL that takes the code (Estafeta, Mercado Libre, unknown S10 posts): the tap
opens the carrier's tracking page and copies the code, with the toast "Tracking number copied" / "Número de rastreo
copiado" so the user pastes it. Owner decision D3 covers the alternative.

## 4. Live status (later)

> **Superseded 2026-12-18 (owner):** live status is in v1, through Plain's server, with one
> aggregator (17TRACK by the owner's choice on cost, AfterShip kept as an option; `docs/decisions.md`
> "Package status"), for signed-in accounts.
> Contract: `docs/messages-api.md` §16b. Privacy policy proposal: §13 below. The research below
> is kept as it was.

| Provider | Free tier and limits | Source |
|---|---|---|
| DHL Unified Tracking | Free; 250 calls a day, 1 per 5 s | [DHL FAQ](https://support-developer.dhl.com/support/solutions/articles/47001249492-is-the-dhl-shipment-tracking-unified-api-free-of-charge-) |
| USPS | Web Tools retired 2026-01-25; new REST APIs, new credentials; 60 an hour (vendor blog, UNVERIFIED) | [USPS](https://www.usps.com/business/web-tools-apis/welcome.htm) |
| FedEx Track | 100K a day per project; OAuth token 1 h | [FedEx](https://developer.fedex.com/api/en-jm/guides/ratelimits.html) |
| UPS Track | OAuth, per-key limit; whether terms allow other people's parcels: UNVERIFIED | [UPS agreement](https://filexfer.ups.com/assets/resources/webcontent/en_GB/ups_api_access_agreement.pdf) |
| Ship24 (aggregator) | 10 shipments a month free; about $0.04–0.06 each | [Ship24](https://www.ship24.com/tracking-api) |
| 17TRACK API | about $119 a year for 5,000 (competitor's figure) | [Track123](https://www.track123.com/blog/track123-vs-17track) |
| AfterShip | 50 a month free; sources conflict on paid | [AfterShip](https://www.aftership.com/blog/tracking-platform-tiers-for-growing-brands) |
| EasyPost / Shippo | $0.01–0.03 per tracker | [EasyPost](https://support.easypost.com/hc/en-us/articles/360042414212-Billing-FAQs), [Shippo](https://support.goshippo.com/hc/en-us/articles/360003855652-Shippo-Subscription-Plan-Overview) |

- **On the device or through Plain's server.** Every API needs a secret key or an OAuth secret. A key
  in the app leaks and burns a shared quota. So status goes through Plain's Go server, which then
  sees codes. The private shape (Deliveries' model,
  [Junecloud](https://junecloud.com/support/deliveries-privacy-overview.html)): the app sends only
  the code and carrier, no account id, on a separate unauthenticated endpoint; the server keeps
  nothing (no request log of codes, no table), answers with a status word and time, and caches by
  a keyed hash for minutes only. A privacy-policy change and `docs/privacy.md` edit come with it.
- **Live Activities and delivery notifications** need the server to poll carriers and push through
  APNs with per-activity push tokens, inside an hourly budget
  ([ActivityKit](https://developer.apple.com/documentation/activitykit/starting-and-updating-live-activities-with-activitykit-push-notifications)).
  That means the server holds a list of codes per device for as long as a package is open: a real
  privacy cost.
- **Worth it now? No.** v1 proves the save-and-find loop with zero new data leaving the phone.
  Status is a v2 lane once people save packages (§9).

## 5. Comparable products

| Product | Good | Bad |
|---|---|---|
| Parcel ([site](https://parcelapp.net/)) | 300+ carriers; Amazon login stays on the device | Push is paid; where status is fetched: UNVERIFIED |
| Deliveries ([privacy](https://junecloud.com/support/deliveries-privacy-overview.html)) | Device-direct where possible, server elsewhere; IP logged apart from codes; iCloud sync it can't read | Manual entry is the main way in |
| 17TRACK | Widest coverage | Heavy ad tracking on the site ([Ghostery](https://www.ghostery.com/whotracksme/websites/17track.net)) |
| Shop ([help](https://help.shop.app/shop/delivery-tracking/track-orders)) | Imports from stores and mail by itself | Reads the whole inbox |
| Apple Wallet orders ([FAQ](https://support.apple.com/en-ca/guide/business/order-tracking-faq-abcbb713dd73/web)) | On the device, smooth | Mail only; needs Apple Intelligence |
| Gmail chips ([Google](https://support.google.com/mail/answer/13073650)) | Status right in the list | US carriers only; opt-in smart features |
| Apple Messages | Code underlined with Track Shipment | The tap goes through Apple ([mjtsai](https://mjtsai.com/blog/2025/11/13/messages-app-violates-tracking-number-privacy/)) |
| Google Messages, Samsung | — | Nothing found: UNVERIFIED |

What Plain takes: Gmail's "status where you already look" (later), Deliveries' privacy split
(later), Apple's underline (now). What no one does, and Plain can: tie a code to the people and
chats that sent it.

## 6. Plain's code today

### 6.1 How a bubble draws links and finds what is in its text

- `FeatureUI/Messages/ChatMeasurer.swift` lays out each message **off the main thread**: it finds
  web links (`links(in:)`, line ~605, through `MessagesCore/Mentions.swift`'s shared
  `NSDataDetector` behind the `mightContainLink` byte prefilter), underlines them and stores
  `layout.links: [(range, url)]`, beside mentions (semibold, accent on others' bubbles). Plain
  Team's automatic answers get no links (assistant guardrails).
- `FeatureUI/Messages/ChatMessageCell.swift` draws text in a `UILabel` and hit-tests with TextKit
  at the tap (`link(at:)`, `mention(at:)`, `Part.link(URL)`, line ~1409).
  `ConversationViewController.swift` (~4891) routes `.link` to `host?.conversation(_:openLink:)`.
- The long-press menu is `menu(for:)` (~4414): reactions, then Open / Open on X / Copy Link for a
  card, Reply, Copy, Save, Edit, Hide, then Report and the delete items.
- Cards: `MessageCardView.swift` and the card in the cell (post cards, link previews); Chat Info's
  gallery has Media, Links, Files tabs (`ChatGalleryTab`).
- **Fit:** a code becomes a third kind of text span next to links and mentions: found by the
  measurer off the main thread, underlined like a link, `Part.packageCode`, and an item in the
  long-press menu. The strip (§7.2) is a part of the cell like the footer.

### 6.2 Pages and the page sheet

- `WebEngine/EngineChoices+DataDetectors.swift`: pages detect phone numbers, addresses, dates and
  flights, **and leave tracking numbers out on purpose** (false positives). v1 keeps that: no
  underlines in pages; More is the way.
- The page's text already reaches Swift once per load: the translation probe posts a 2,000-character
  visible-text sample (`FixedChoices.translateSampleLength`) and the language is recognized in a
  detached utility task (`WebViewPool+Translation.swift`, `receivePageLanguage`). The code check
  rides on that sample and on the page URL; no second script.
- The page sheet (`BrowserViewController.pageSheetModel`, docs/ui-reference.md "Page sheet") has a
  fixed order: address row, tiles, the page's chips (Favorite, Read Later, Send, Comments), **the
  page's rows** (Listen, Site Settings, Save PDF), window chips, places. A block shows only where
  it applies. Save Package belongs in the page's rows.
- Read Later follows `ControlRules.favorite`: a loaded, recordable page (not private). Save Package
  follows the same rule.

### 6.3 Saved lists and sync

- `Storage`: `favorite`, `readingListItem` (+ `readingListSearch` FTS, `unicode61`), history,
  per profile. `FeatureUI/ReadingListView.swift`: a paper sheet, search row, unread then "Read"
  sections, swipe to mark or delete.
- `CloudSync` (`CKSyncEngine`): record types `Favorite`, `FavoritesOrder`, `ReadingItem`,
  `HistoryPage`, … in a zone per profile; URLs, titles and names in `encryptedValues`; random
  record names; change tracking by SQLite triggers into `syncOutbox`; newer change wins
  (docs/decisions.md, "iCloud sync").
- Places in More (`placesForMore()`): History, Reading List, Favorites, Settings, after New Tab on
  the phone bar. Six chips don't fit one row; the sheet already splits tabs chips into their own
  row.

### 6.4 Messages storage, search and jumping to a message

- `message_search` FTS5 over `body` and card fields exists (messages-storage §10), with secure
  delete; no UI queries message text yet (the list's search filters names).
- FTS tokens break on spaces and punctuation: "9400 1000 …" or "1Z 999 AA1 …" would not match a
  saved `1Z999AA1…`. So FTS alone can't find mentions; a normalized index can (§8.2).
- The history log (docs/messages-account-data.md) backfills every message to a new or reinstalled
  device, so a local index rebuilt from the local database covers the whole account.
- `BrowserViewController.openMessages(conversationID:messageID:cause:)` already opens a chat at a
  message (notifications use it).

## 7. The v1 design

### 7.1 Recognize

- `BrowserCore/PackageCodes` (pure, no UIKit): `recognize(text, region) -> [PackageCode]` with
  `range`, `code` (as written), `key` (uppercased, spaces and dashes out), `carrier` (Plain's id:
  `ups`, `usps`, `fedex`, `dhl`, `amazon`, `correos`, `correosMX`, `estafeta`, `canadaPost`,
  `post(XX)` for S10), `trackingURL` (Plain's template or nil). Apple's `DataDetector` runs first
  where available (iOS 26+ is always true on iOS 27.2+), then Plain's rules (§2.3) accept, drop,
  or add.
- Runs in the measurer with links and mentions, off the main thread, behind a prefilter (a run of
  10+ digits or letters-and-digits). Signpost `packageRecognize`.
- Both sides recognize the same text with the same rules. **No protocol change**: older builds see
  plain text.
- Not recognized in: Plain Team's automatic answers, covered or hidden messages, a message being
  sent, emoji-only messages.

### 7.2 In the bubble

- The code in the words: **underlined like a link** (Apple's look; `.regular` highlight style).
- **The package strip** at the bubble's foot, inside the bubble, above the time, one per code (at
  most 2; a third and more: "+1 more" opens the long-press menu):

  ```
  ┌───────────────────────────────────┐
  │ Here's the tracking: 1Z999AA10123…│
  │ ───────────────────────────────── │
  │ UPS · 1Z999AA10123456784      [▢] │   ▢ = shippingbox, ■ = shippingbox.fill (accent)
  └───────────────────────────────────┘
  ```

  - Left: carrier name (semibold, footnote) and the code in monospaced digits, truncated in the
    middle. A tap on the strip's words = Track (new tab).
  - Right: the save button, 44 pt target. `shippingbox` (ink) → `shippingbox.fill` (accent) with
    `.symbolEffect(.replace)` and `Haptic.success`; Reduce Motion: crossfade. VoiceOver: "Save
    package, UPS" / "Saved, Shoes".
  - The same saved state shows on every bubble with that code, in every chat (the key decides).
- **A tap on the underlined code**: opens tracking in a new tab, as links do (`openLink`), with
  Plain's link cleaning; the chat closes, over the page and beside it, as for any chat link.
- **Long press on the message**: the menu gains, after Open/Copy Link: **Track Package**, **Save
  Package…** (or **Show Package** once saved), **Copy Tracking Number**. With two codes, each item names its
  carrier ("Track UPS Package").

### 7.3 Save with a name

- A tap on `shippingbox` opens **a small paper card hanging on the button** (popover rule:
  "a confirmation comes from the control that asked"): title "Save Package", a name field with the
  keyboard up and a suggestion selected, so typing replaces it, and Save. Return saves. A swipe or
  a tap outside cancels.
- The suggestion: the sender and carrier ("From Ana · UPS"; own message: "UPS package").
- After Save: the card folds into the button (`Motion.content`), the glyph fills. No toast: the
  glyph is the answer.
- A tap on a filled glyph opens the package's detail (not unsave: a saved name is work the user
  did; deleting is in the detail and the list's swipe).

### 7.4 The Packages place

- **"Packages"** (`shippingbox`): a chip in More's places, after Reading List, **only while at
  least one package is saved** (a place earns its spot). With six chips the places row splits like
  the tabs row does today; the lane checks the narrowest iPhone and the Duo's outer screen
  (docs/device-matrix.md).
- No key command in v1; a Spotlight or App Intent door is later (§9).
- **The sheet:** paper form sheet like Reading List: title "Packages", Done, a search row (name,
  code, carrier), then sections:
  - **(no header)**: packages not yet marked received, newest first.
  - **"Received"**: marked received, kept 30 days, then gone (`FixedChoices`, reason: a delivered
    package is clutter; the chat still has the code).
- **A row:** name (headline), "UPS · 1Z99…4784" (monospaced, secondary), and the newest mention's
  face and date on the trailing edge ("Ana · Tue"). Tap: the detail. Swipe right: Received /
  Not Received; swipe left: Delete (no confirm: one item, as history rows).
- **Empty state** (only reachable after deleting the last one, since the chip hides): one line.

### 7.5 The package detail

Pushed in the same sheet (`NavigationStack`):

1. **Header:** the name in New York (tap to rename in place), the carrier, the code in monospaced
   type with Copy (`doc.on.doc`; a check answers in place).
2. **Track** — a full-width capsule in the accent: opens the carrier page in a new tab and closes
   the sheet.
3. **"Mentioned In"** — one row per message that has the code, newest first: avatar, chat name,
   the message's line with the code in bold, the date. Tap: the chat opens at that message, which
   flashes (`openMessages(conversationID:messageID:)`). Grouped by chat when one chat has several
   ("Ana · 3"), expandable.
   - The page it was saved from, if any: "Saved from shop.example.com" row (a tap opens it).
   - None at all (saved from a page, never in a chat): the section is absent.
4. **Received** toggle row (checked when received).
5. **Delete Package** — the quiet red text button at the end (docs/ui-reference.md "Quiet
   destructive actions"), with its confirmation hanging on it.

Signed out of Messages: the detail has no Mentioned In; nothing else changes.

### 7.6 More on a page with a code

- **Where the code comes from:** the page URL first (a carrier tracking page carries it: `tracknum`,
  `trknbr`, `tracking-id`, `tLabels`, `tracking-number`, Amazon's path), then the text sample
  under the rules of §2.3 (weak forms need a cue word on the page).
- **The row:** in the page's rows, before Site Settings: **"Save Package"**, `shippingbox`, with
  "UPS · 1Z99…4784" under it. A tap opens the same naming card, hanging on the row. Saved: the row
  says **"Package Saved"** in the accent, `shippingbox.fill`, and a tap opens its detail.
- **Several codes on the page:** the row becomes a menu, one item per code ("UPS · 1Z99…4784"),
  each saving that one. This is a new menu in More, against "No More inside More" (owner decision
  D5).
- Not on: private tabs, failed pages, Reader (the reader's text is the same page; v1 uses the
  page's sample only), PDFs.
- The saved package records the page (URL and title) as its source.

### 7.7 Wording (proposals)

| Place | English | Spanish |
|---|---|---|
| The place, sheet title | Packages | Paquetes |
| Strip save button (VoiceOver) | Save Package | Guardar paquete |
| Saved state (VoiceOver value) | Saved | Guardado |
| Naming card title | Save Package | Guardar paquete |
| Name field placeholder | Name | Nombre |
| Suggestion | From Ana · UPS / UPS package | De Ana · UPS / Paquete de UPS |
| Save button | Save | Guardar |
| Menu | Track Package | Rastrear paquete |
| Menu, two codes | Track UPS Package | Rastrear paquete de UPS |
| Menu | Save Package… / Show Package | Guardar paquete… / Ver paquete |
| Menu | Copy Tracking Number | Copiar número de rastreo |
| Page row (saved) | Package Saved | Paquete guardado |
| Detail button | Track | Rastrear |
| Detail section | Mentioned In | Mencionado en |
| Detail source row | Saved from shop.example.com | Guardado desde shop.example.com |
| Received (section, row, swipe) | Received / Not Received | Recibido / No recibido |
| Delete | Delete Package | Eliminar paquete |
| Delete confirmation | Delete "Shoes"? / Delete | ¿Eliminar «Zapatos»? / Eliminar |
| Empty | Packages you save show here. | Aquí aparecen los paquetes que guardas. |
| Search prompt | Search Packages | Buscar paquetes |
| No URL for the carrier (toast) | Tracking number copied | Número de rastreo copiado |
| More rows (with a count) | +1 more | +1 más |

Owner, 2026-12-20: people read "tracking number" (Spanish "número de rastreo", plural "números de rastreo"), never "code". Earlier choice, "Código" over "número de guía" (Mexico) or "número de seguimiento" (Spain), was one short word that
reads right in both.

## 8. Data model and sync

### 8.1 Saved packages (browser data, `Storage`, synced)

```sql
-- migration vN.packages, per profile like the reading list
CREATE TABLE "package" (
  "id" INTEGER PRIMARY KEY AUTOINCREMENT,
  "key" TEXT NOT NULL UNIQUE,      -- normalized code: uppercase, no spaces or dashes
  "code" TEXT NOT NULL,            -- as first seen, for display
  "carrier" TEXT NOT NULL,         -- Plain's carrier id
  "name" TEXT NOT NULL,
  "savedAt" DATETIME NOT NULL,
  "receivedAt" DATETIME,           -- null = open
  "sourceURL" TEXT, "sourceTitle" TEXT  -- the page it was saved from, if any
);
CREATE INDEX "package_on_receivedAt_savedAt" ON "package"("receivedAt", "savedAt");
-- packageSearch: FTS5 over name, code, carrier; unicode61 remove_diacritics 2 (as the others)
```

- **Sync:** new CloudKit record type `Package` in the profile's zone; `code`, `name`, `carrier`,
  `sourceURL`, `sourceTitle` in `encryptedValues`; random record name. Merge: same `key` on two
  devices is one record (the smaller record name wins, as for favorites); name and received state:
  newer change wins. Triggers write `syncOutbox` as for `readingListItem`.
- **Clear History and Data:** clears packages too (they are kept browsing data). Delete Profile
  deletes its zone, packages with it.
- The trailing face on a list row comes from the mentions read (§8.2), never stored here.

### 8.2 Mentions (Messages data, local only, never synced)

```sql
-- Messages migration m_.package_mention
CREATE TABLE package_mention (
  key TEXT NOT NULL,
  message_id INTEGER NOT NULL REFERENCES message(id) ON DELETE CASCADE,
  conversation_id INTEGER NOT NULL,
  PRIMARY KEY (key, message_id)
) WITHOUT ROWID;
CREATE INDEX package_mention_on_message ON package_mention(message_id);
```

- Written by the engine in the same transaction as the message: receive, send, edit (old rows out,
  new in), unsend and delete (cascade). Codes are found with the same `PackageCodes` rules; a
  SQLite trigger can't call Swift.
- **Backfill:** once after the migration, at idle, in batches off the main thread; and for history
  the log brings to a new device (that path writes messages, so it writes mentions).
- **Read:** `MessagesService.packageMentions(key:) async -> [PackageMention]` (conversation, message,
  author, date, a line of text), with storage's existing rules: requests and blocked authors
  excluded, hidden chats only after unlock. A second read gives the newest mention per key for the
  list rows.
- **Why not FTS:** spaced or dashed codes split into tokens (§6.4). Why not the server: it can't
  read messages (E2EE). Why not sync mentions: each device holds the same messages, so each builds
  the same index.
- **Sign Out / Delete Account** deletes the Messages database, mentions with it. Saved packages stay
  (browser data).
- Size: a row is about 40 bytes; 10,000 codes in history is under half a megabyte.

### 8.3 Layers

`PackageCodes` and carrier URLs in `BrowserCore` (pure, `swift test` on macOS); the `package`
store in `Storage`; the sync record in `CloudSync`; mention writes and reads in `Messages`; the
strip and cell parts in `FeatureUI/Messages`; the Packages sheet and detail in `FeatureUI`
(SwiftUI: a low-frequency screen); the page row and the wiring in `ShellUI`. One way down, as
AGENTS.md wants.

## 9. Later (not v1)

1. **Live status** through Plain's server with no logs (§4), shown as one word on the row and the
   strip ("In Transit", "Delivered"), and "Received" set by itself on delivery.
2. **Delivery notifications and a Live Activity** for a package out for delivery (server push).
3. **Chat Info "Packages" tab** beside Media, Links, Files.
4. **Send a saved package** to a chat as a card (name, carrier, code).
5. **Underlined codes in pages** (strong forms only), if the More row proves too hidden.
6. **Spotlight, a widget, an App Intent** ("Show my packages").
7. **Carrier logos** (licensing per carrier) and more carriers as fixtures prove them.
8. **Wallet orders** if Apple opens adding orders to apps.

## 10. Privacy

- Recognition: on the phone; Apple's detector's locality **UNVERIFIED** until the lane's offline
  test passes (§1.1). Plain sends no code anywhere by recognizing it.
- Opening: only to the carrier, only on the user's tap, through Plain's blocking. Never Apple's
  redirect or a neutral tracker.
- Saved packages: in iCloud with encrypted fields (end to end with Advanced Data Protection, as
  the reading list). Mentions: never leave the device.
- Private tabs: no Save Package (as Read Later).
- `docs/privacy.md` needs no change for v1 (no new data leaves the phone; iCloud sync already
  covered). Live status later needs a policy change.

## 11. Risks

| Risk | Mitigation |
|---|---|
| False positives underline order or phone numbers | Strong/weak rule, cue words, Apple agreement, negative fixtures; weak forms can be cut entirely |
| Apple's detector misses Spanish-market codes | Plain's own S10, Correos `PQ`, Estafeta 22-char rules; real-code fixtures |
| Apple's detector sends data (unproven) | Offline test in the lane; if it fails, use only Plain's rules |
| Detector cost in long chats | Prefilter; off-main measurer; signpost and a perf-log entry |
| Carrier URLs change or block | URL templates in one table with a test per carrier; no-URL fallback copies the code |
| Places row overflows on small screens | Chip only while saved; matrix rows on SE and the Duo outer screen |
| Mentions index drifts from messages | Same transaction as message writes; integrity test after every storage scenario |
| A code in a hidden or blocked chat leaks into Mentioned In | Same exclusions as message search; tests |

## 12. Open decisions for the owner

| # | Decision | Recommended | Alternatives |
|---|---|---|---|
| D1 | The place's name and home | **"Packages", a chip in More's places, only once one is saved** | Inside Reading List as a second section; a row at the top of the Messages list (only for signed-in users) |
| D2 | The save control in the bubble | **A package strip at the bubble's foot with the `shippingbox` button** | An inline glyph right after the code in the text; long-press menu only |
| D3 | A code whose carrier has no tracking URL (Estafeta, Mercado Libre) | **Open the carrier's tracking page and copy the code** | Open a neutral tracker (17TRACK: ad trackers); don't recognize those carriers in v1 |
| D4 | Naming at save | **The naming card every time, suggestion selected** | Save at once, rename in the detail; name only from the detail |
| D5 | Several codes on one page | **A menu in the Save Package row (an exception to "No More inside More")** | Only the first code; a sheet listing them |
| D6 | Received packages | **Kept 30 days in "Received", then gone** | Kept forever; deleted on Received |
| D7 | Weak, digits-only formats (FedEx 12/15, DHL 10, Estafeta 10) | **Recognized only with Apple's agreement and a cue word** | Never in v1 (strong forms only); always (more false positives) |
| D8 | Live status | **Later, through Plain's server with no logs** | Never (privacy over convenience); now (needs keys, server work and a policy change) |
| D9 | Saved packages' sync home | **iCloud, per profile, like the reading list** | The Messages account's sealed settings record (follows the Plain account, needs sign-in, 64 KB cap) |

## 13. Privacy policy change for package status: PROPOSAL (owner approves the words)

Status: proposal, 2026-12-18, lane `package-status-server`. Not in `docs/privacy.md` or the
server's copy until the owner approves the words; both change together (AGENTS.md), before prod
gets a 17TRACK key (`docs/messages-operations.md` §9.8, rollout step 4). `docs/terms.md`
needs no change (no new service promise beyond what the policy says).

What the server does (wire §16b), which the words must match: the app sends saved packages'
codes (and Plain's carrier guess) with the account's session; the server keeps one cache row per
code under a keyed hash, with no account; 17TRACK receives the code and the carrier guess under
Plain's account, with nothing about the person, and keeps it on servers in the United States; when
the package is marked Received or deleted the app sends the code once more, and the server has
17TRACK stop and delete it and drops its row; otherwise the row goes 7 days after delivery, 14 days
unasked, or at 60 days, and 17TRACK stops tracking on its own (30 days after the last news, or 15
days after delivery) and deletes the code 90 days after that; no log holds a code.

**1. The second paragraph's first sentence** (today: "Messages, Site Comments and reporting a
summary are the only things that use Plain's own server, and only when you use them."):

> Messages, Site Comments, reporting a summary and package status are the only things that use
> Plain's own server, and only when you use them.

And, after "Reading Site Comments needs none.":

> Package status needs one too.

**2. A new bullet, after "Reporting a summary":**

> - **Package status:** when you save a package while signed in, Plain shows how it's doing (in
>   transit, out for delivery, delivered or a problem). For that, your phone sends the package's
>   tracking code and the carrier Plain guessed to Plain's server, with your account, when you
>   open Packages or a saved package, and from time to time in the background while the package
>   is on its way. Plain's server asks 17TRACK, a tracking service, for the status: 17TRACK gets
>   the code and the carrier, never your account, name, address or anything else about you, and
>   keeps them on servers in the United States. Plain's
>   server keeps no list of whose packages these are: it keeps one copy of the latest status for each
>   code, filed under a scrambled form of the code (never the code itself), shared by everyone who
>   saved it, and never writes a code in its logs. Its limits count how many codes your account asks
>   about, for at most 2 days, without the codes. When you mark a package Received or delete it, Plain
>   tells its server, which deletes its own copy and tells 17TRACK to stop tracking the code and
>   delete it (if 17TRACK can't be reached, Plain tries again later). Otherwise Plain's copy goes 7 days after the package is delivered, after 14 days with
>   nobody asking, or after 60 days at most; 17TRACK stops tracking on its own 30 days after the
>   last news or 15 days after delivery, and deletes the code 90 days later. Backups may hold
>   Plain's copy up to 4 weeks longer. Codes in your chats are never sent: only
>   packages you save. Signed out, or in a private tab, nothing is sent and Packages shows no status.

**3. "Who else handles it"**, after the Resend sentence's list (before "notifications go
through Apple's push service"):

> 17TRACK gets the tracking codes of packages you save, to find their status (see Package
> status);

(The paragraph's next sentence, "Each handles only what its part needs, only to run Plain's
service, under a data processing agreement that protects it as this policy does.", then covers
17TRACK: its DPA makes it a processor bound to Plain's instructions, and its terms say it does not
sell the data (`docs/decisions.md`, "Package status"). If the provider is switched to AfterShip,
the name in these three places changes, and "in the United States" goes.)

**Open points for the owner:**

- 17TRACK's license agreement (§2.2.2) needs its prior written consent for a service that tracks
  for third parties; get it, and accept its DPA, before prod gets a key (`docs/decisions.md`).

- "Signed out, or in a private tab, nothing is sent" assumes the app lane shows no status in
  private tabs, where saving a package is off anyway (§10). The app lane confirms.
- The background refresh is iOS's `BGAppRefreshTask`, at times iOS picks; "from time to time" is
  honest about that. A firmer promise ("at most every 30 minutes") is possible: the server's
  `refresh_after_s` already sets that floor.

