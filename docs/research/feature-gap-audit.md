# Feature gap audit: Plain against other mobile browsers

Date: 2026-12-08. Code state: `dev` at d1174c64.

What a user gets from Safari, Chrome, Firefox, Brave, Edge, Arc Search, Orion, Vivaldi,
DuckDuckGo, Opera or Samsung Internet that Plain does not give. Eight auditors each took one
category, listed the competitor features, and checked Plain's code for each. About 600 features
were checked. This file keeps the gaps, not the features Plain already has.

## How to read this

- **Missing**: no code for it, and no decision against it.
- **Partial**: some of it exists. The row says what is left.
- **Deliberately out**: a line in `docs/decisions.md`, `FixedChoices.swift`, `docs/plan.md` or
  `docs/state-rules.md` rejects it. Listed so the choice can be looked at again, not as a defect.
- **Not possible**: iOS gives a third-party WKWebView browser no public way to do it.
- Paths are under `Packages/PlainKit/Sources/` unless they start with `docs/` or `Plain/`.
- Status rests on code reading. Nothing here was run on a device or simulator. Competitor facts
  come from the auditors' knowledge, with web checks for 2025–2026 changes; section 12 lists what
  stayed unconfirmed.

## 1. Check on a device first

These are risks, not confirmed gaps. Each could mean a core flow is broken today.

| Risk | Why | How to settle it |
|---|---|---|
| Apple Pay may be off in every tab | Plain injects user scripts into every web view (`WebEngine/WebViewPool.swift:380-395`), some in the page world (`ContentBlocking/CookieBanners.swift:444`, `WebEngine/AccessRequestWatch.swift:33`). WebKit has turned the payment APIs off in documents with injected scripts (WebKit bugs 197751, 282078; bug 236254 later relaxed it). | Run `ApplePaySession.canMakePayments()` on a merchant page in the TestFlight build. |
| Password AutoFill, passkeys and one-time codes | All depend on `com.apple.developer.web-browser`. The device check is still open (`docs/feedback.md:182`). Plain Dev is signed without it. | Do the open check in the TestFlight build. |
| Large Content Viewer on the phone bar | `ShellUI/ButtonBar.swift:127` adds the interaction, but `BarButton` never sets `showsLargeContentViewer`. The pill has none and its text stops at XXXL. | Long-press a bar button at an accessibility text size. |
| Accept-Language | The app declares no localizations, so a phone set to another language may get English pages. | Load a language-detecting site on a non-English phone. |
| Punycode in the pill | The pill prints `url.host()` as given (`ShellUI/AddressPill.swift:743`). No IDN display rule exists. | Open a non-Latin domain and a lookalike domain. |
| Full Keyboard Access | No focus API is used on tab cards, strip, sidebar rows or page-sheet tiles. | Turn on Full Keyboard Access and tab through the chrome. |

## 2. Top gaps

Ranked by how many users notice and how much they lose. Size is a rough build estimate.

| # | Gap | Who has it | Size | Note |
|---|---|---|---|---|
| 1 | Localization | Everyone (40–100 languages) | large | English only, zero string catalogs. About 275 strings already use `String(localized:)`. Also unlocks the RTL layout code, which no user can reach today. |
| 2 | Share extension | Chrome, Firefox, Edge, Brave, Opera, DDG | medium | No way to send a link to Plain's reading list or favorites from another app. The only extension target is `PlainWidgets`. |
| 3 | Add to Home Screen | Safari, Chrome, Edge, Firefox, DDG | small | Plain has the entitlement. The share sheet passes only a URL item (`ShellUI/BrowserViewController.swift:2296-2298`); it must also pass the tab's `WKWebView`. |
| 4 | Address and card autofill | Safari, Chrome, Edge, Firefox, Samsung | large | No store, no fill. Every checkout form is typed by hand unless system QuickType helps. |
| 5 | Listen to Page | Safari, Edge, Samsung, Opera | medium | No `AVSpeechSynthesizer` anywhere. The reader text is already extracted. |
| 6 | Link tracking parameters | Safari, Brave, Firefox, DDG | small | No stripping of `utm_`, `fbclid`, `gclid`; no "copy clean link". |
| 7 | Inline completion in the address field | Safari, Chrome, Firefox, Edge, Brave | medium | Deferred, not rejected (`docs/decisions.md:2016`). |
| 8 | Default page zoom for all sites | Safari, Chrome Android, Samsung, Edge | small | Zoom is per site only. Low-vision users zoom every site by hand. |
| 9 | Special files open the slow way | Safari, Chrome | small each | `.pkpass`, `.ics`, `.vcf` and `.usdz` land in Downloads with no Add to Wallet, Calendar, Contacts or AR sheet. |
| 10 | Phone numbers and addresses are not tappable | Safari | one line | `dataDetectorTypes` is never set on tab web views. |
| 11 | Image long-press menu | Safari, Chrome | small | Only Save and Copy (`WebEngine/LinkMenuRules.swift:5-9`). Plain's menu replaced WebKit's, which gave Share, Look Up and Copy Subject. No Open Image in New Tab, no search by image. |
| 12 | Silent popup blocking | Chrome, Firefox, Edge | medium | A sign-in or payment popup opened after an `await` fails with no notice and no per-site allow (`WebEngine/WebViewPool.swift:349`, `:1689`). |
| 13 | Half-built tab features | Safari, Chrome | small each | Pinned tabs: `TabStore.setPinned` exists, nothing calls it. Audio: `Tab.isPlayingAudibly` is tracked, nothing shows it. Recently closed: 25 batches kept, no list to pick from. |
| 14 | Per-site website data | Safari, Chrome, Firefox, Edge | small | No `fetchDataRecords`. Clearing is all sites, all time. No "forget this site". |
| 15 | QR scanner | Chrome, Firefox, Edge, Brave, Opera, DDG | small | VisionKit `DataScannerViewController`. |
| 16 | Export | Safari, Chrome, Firefox, Edge | small–medium | Import only. No BrowserKit export (iOS 26.4+), no bookmarks or history file. |
| 17 | Report a broken site | Firefox, Edge, Brave, DDG | small | Blocking is always on and users have no report path. |
| 18 | Camera and microphone indicator | Safari, Chrome Android | small | `isCapturingMedia` is tracked (`WebViewPool.swift:2248`); the chrome shows nothing and offers no stop. |
| 19 | Home Screen quick actions | Every major browser | trivial | No `UIApplicationShortcutItem`. |
| 20 | YouTube ads and scriptlets | Brave, Orion, AdGuard | large, ongoing | Rule lists cannot do it. Needs injected scripts, which also touches the Apple Pay risk above. |
| 21 | Ask about this page | Chrome (Gemini), Edge, Brave, Opera | medium | Plain summarizes articles only. No questions, no non-article pages. |
| 22 | Fingerprinting protection | Safari (default since iOS 26), Brave, Firefox | medium | Safari's switch is private. The public route is a page-world script, with a breakage cost. |

## 3. Address bar, search and navigation

**Missing**

- Fill arrow on a suggestion to refine it; swipe or long-press to remove a history suggestion.
- Recent search queries on focus. The focus sheet shows recent pages, not queries.
- Calculator and unit answers in suggestions.
- Preload of the top hit while typing.
- "On This Page" find row in suggestions.
- Search the selected page text ("Search Web"). No `buildMenu(with:)` override on the web view.
- Visual Look Up and search by image; search with a camera photo.
- Per-query engine switch and `@tabs` / `@history` shortcuts; keyword search; OpenSearch discovery.
- Separate search engine for private tabs.
- ⌘-click and middle-click to open a link in a new tab. `WKNavigationAction.modifierFlags` is never
  read (`WebEngine/TabWebViewHandler.swift:33-60`).
- Certificate details. `CertificateError` carries the trust object unused
  (`WebEngine/EngineProtocols.swift:214`).
- HTTPS-only mode with a warning page before an HTTP site.
- Lookalike-domain warning.
- Shared with You on the start page; news feed; overscroll actions.

**Partial**

- Custom search engines: one only (`BrowserCore/SearchEngine.swift:134-157`).
- Paste and Go: URLs only, no Paste and Search, not on the pill's long-press.
- Reload without content blockers: only the sticky per-site switch, no one-time reload.
- Single-word hosts (`nas:8080`, `router`, `intranet/`) become searches
  (`BrowserCore/AddressBarInput.swift:44-71`). No "did you mean http://…".
- Internal pages: `about:blank` only.
- Frequently visited: the focus sheet shows the 4 newest pages, not the most visited.
- Other-device tabs: in the tabs menu only, not on the start page or in suggestions.
- Hardware keys: no Up/Down through suggestions, no Tab to accept, no ⌘Return for a new tab.
- Auto-reload when the connection returns: only on Plain's own cellular/Wi-Fi switch
  (`SystemAccessMonitor.swift:120-126`).
- Link menu: no Add to Reading List or Favorites for a link, no Copy Link Text.
- URL keyboard: no `.com` or `/` accessory row.

**Deliberately out**

- Top/bottom bar choice on phones. `docs/plan.md:153` rules out toolbar customization, and the
  bar is fixed per screen (`docs/decisions.md:188`, `:4627`). Three auditors ranked this high:
  Safari 26 offers Compact, Bottom and Top, and Chrome, Firefox, Edge, Brave and DDG offer top.
- Suggestions on/off switch; start page background and section toggles; Privacy Report card on
  the start page; "Open in App" banner (`docs/decisions.md:7301`).

## 4. Tabs, windows and profiles

**Missing**

- Select several tabs to close, share, bookmark or move.
- Send a tab to another device; close a tab on another device.
- Sort tabs by title or site.
- Mute a tab. No public WKWebView mute; a media-element script misses Web Audio.
- Duplicate tab; close tabs to the right; close duplicate tabs; rename a tab.
- Move a tab to another profile. It would reload in the new data store and lose its sign-in.
- Bookmark all tabs; copy all links.
- Add to Favorites or Read Later from a tab card.
- Fire button (close every tab and wipe data in one tap); whole-app lock.

**Partial**

- Pinned tabs, audio indicator, recently closed list: see the top table, row 13.
- Drag a tab to another window: opens a copy of the link, the original stays
  (`TabGalleryUI/TabDrag.swift:5-9`).
- Shortcuts actions: no Close Tab, Close All, Get Open Tabs or Switch Profile.
- Compact list view of tabs on a phone: layout is picked by width only.

**Deliberately out**

- Tab groups, shared groups, tab stacks (`docs/decisions.md:2250`). Profiles and auto-archive
  stand in. The most-used competitor feature in this category.
- Tab count badge (`docs/state-rules.md:141`).
- Setting to close private tabs on exit (`FixedChoices.swift:1396-1401`).

## 5. Privacy and security

**Missing**

- Link tracking parameter stripping, and copy or share without tracking.
- Global Privacy Control. The iOS 27.2 SDK has `WKWebpagePreferences.globalPrivacyControlEnabled`.
- Fingerprinting protection.
- Filter list updates between app releases. Lists are bundled
  (`ContentBlocking/RuleListManifest.swift:122`), so blocking ages until the next build.
- Scriptlets, procedural cosmetic rules, YouTube ad handling.
- Per-site website data viewer and delete; "forget this site"; delete all history from one site.
- Social embed blocking (Fanboy Social list is not bundled).
- AMP bypass and redirect-tracker skipping.
- Download confirmation and malicious-download warning.
- Hide IP: a proxy or VPN, Tor, encrypted DNS setting.
- JavaScript off, block all cookies, Do Not Track.
- Email aliases; managed (MDM) configuration; forced safe search.
- Filter list choice and custom rules. Fits the no-options rule, but no decision records it.

**Partial**

- Clear by time range: Last Hour / Today / All exist for history only
  (`FeatureUI/HistoryView.swift:103-106`). Website data clears all time only
  (`AppWebsiteData.swift:102-106`). No "today and yesterday".
- Permissions: remembered per site, but viewable and changeable only on that site. No list
  across sites.
- Private tabs share one ephemeral store (`WebEngine/WebViewPool.swift:1504`), so a site can link
  two private tabs in a session.
- App switcher cover: private tabs only.
- Password on HTTP: warned for HTTP Basic auth, not for form password fields.
- Security details: "Not Secure" only. Nothing for secure pages.

**Deliberately out**

- Global blocking off switch (`FixedChoices.swift:26-29`).

## 6. Passwords, autofill, forms and payments

**Missing**

- Address, name, email and phone autofill of a whole form.
- Card autofill, saving a card after checkout, card scan with the camera.
- Form history (values typed before).
- Client certificates. `NSURLErrorClientCertificateRequired` becomes a load error
  (`BrowserCore/LoadFailure.swift:104-105`).
- Legacy TLS warn-and-continue (`shouldAllowDeprecatedTLS` is not implemented).
- Price tracking, coupons, order tracking.

**Partial**

- HTTP auth credentials last for the session only (`.forSession`,
  `ShellUI/BrowserViewController+EngineHost.swift:102`).
- Form resubmission: asks only for a page restored after relaunch or discard. A live reload of a
  POST result resends with no question (`WebViewPool.swift:1073-1087`).
- Typed form text is tracked (`UserScripts.swift:104-113`) but the code that discards background
  tabs never reads it, so a half-filled form can be lost.
- Sign in with Apple: the web flow works; no native sheet (Safari-private).

**Deliberately out**

- Offer to save or update a password, strong password suggestion, built-in password manager,
  password import (`docs/decisions.md:846-851`, `FixedChoices.swift:163-169`). The cost: a user
  who signs up inside Plain does not get the password saved to Keychain, where Safari would
  save it. iOS 27.2 adds a public `willSubmitForm` hook that makes an own save prompt possible.

## 7. Page tools, reading, media and downloads

**Missing**

- Listen to Page.
- Ask about this page; summaries of non-article pages.
- Always translate a language; never translate a language or site; translation inside iframes.
- Reader: automatic per site, table of contents.
- Highlights (addresses, people, directions) and data detectors.
- Image menu items (top table, row 11); Live Text on images; image viewer.
- Copy link to highlight (text fragments).
- Download pause; choice of download location; auto-clear of the list; Files placeholder.
- Wallet, Calendar, Contacts and AR hand-off (top table, row 9).
- Per-site autoplay; inline playback speed; Video Viewer mode.
- Background video playback (YouTube); offline media playlist; video download. All carry terms
  of service and App Review risk.
- QR code for a page; RSS detection; Smart App Banners; inline App Store sheet.
- Web Inspector in release builds. `isInspectable` is DEBUG-only
  (`WebEngine/WebViewPool.swift:565-567`).
- View source; user-agent switcher beyond desktop/mobile.
- Notify Me (watch a page for changes, Safari on iOS 27).
- Default text size or minimum font size; night dimming; data saver.

**Partial**

- Reader has no button in the pill when an article is detected. It is one level down in the
  page sheet.
- Summarize works only on detected articles and on devices with Apple Intelligence.
- Downloads stop about 30 seconds after the app leaves the foreground (`docs/decisions.md:5892`).
- PDF: WebKit's built-in view only. No thumbnails, outline or form fill of Plain's own.
- Share sheet: no format choice (PDF, Reader PDF).

**Deliberately out**

- Reader fonts, themes and text size (`docs/decisions.md:258`). Leaves dyslexic and low-vision
  readers without the fonts and spacing other readers give.
- Web archive (`docs/decisions.md:2038`); download resume (`docs/decisions.md:5878`);
  global desktop mode (`FixedChoices.swift:180-186`).

## 8. Bookmarks, history, sync and iOS integration

**Missing**

- Share extension and action extension.
- Home Screen quick actions.
- Export (BrowserKit, bookmarks HTML, history).
- Sync to non-Apple devices. CloudKit only; no desktop, Windows or Android client.
- Sync of settings and per-site choices.
- Download-finished notification; Live Activities for downloads.
- Focus filter that picks a profile.
- Shortcuts: get page contents, run JavaScript on the page, add to Reading List.
- Spotlight for open tabs and the reading list (favorites only today).
- Favorites bar on wide screens; edit a favorite's URL; sort favorites; bookmark tags and keywords.
- Full-text search of page content in history.
- In-app what's-new screen (planned, not on `dev`); rating prompt; help screen; privacy policy row.
- Firefox `places.sqlite` import.

**Partial**

- Widgets: one Search widget. No favorites grid, reading list or open-tabs widget.
- Favorites sheet: no search field, no multi-select delete. Matters after a large import.
- Reading list sync carries the link; offline copies stay on the saving device.
- Crash reporting: Apple's Organizer and TestFlight logs only, no MetricKit.
- Mac: runs as the iPhone/iPad app on Apple silicon. No Catalyst build.

**Deliberately out**

- Bookmark folders (`FixedChoices.swift:591`, `docs/decisions.md:2032-2035`). Imported folder
  trees are flattened.
- Sync UI and per-type sync switches (`docs/decisions.md:7111`, `:7176`).
- Spotlight history (`FixedChoices.swift:1380`); Siri donations of visited pages
  (`docs/decisions.md:1879-1880`); tab and bookmark App Intent entities
  (`docs/research/system-integration.md:22`).

## 9. Web platform and extensions

**Missing**

- Web extensions. `WKWebExtension` is public since iOS 18.4, but a third-party browser cannot use
  the user's installed Safari extensions; extensions must be bundled or side-loaded. Deferred in
  `docs/plan.md:318`.
- Userscripts and userstyles.
- Camera/microphone indicator and stop control.
- Instant-back hook (iOS 26); input suggestions (iOS 26) and form-submit hook (iOS 27).
- Proxy configuration; Web Bluetooth/NFC/USB shims; `javascript:` bookmarklets.

**Partial**

- Toolbar tint uses `underPageBackgroundColor` only, not `theme-color`.
- Lockdown Mode: applied by the system, no per-site exclusion.
- Negotiate/Kerberos: system default only.

Plain covers the rest of the delegate surface: dialogs with abuse limits, popups as child tabs,
auth challenges, certificate errors, scheme prompts, universal links, downloads, camera,
location and motion permissions, crash recovery, session restore, content rule lists.

## 10. Accessibility, input and settings

**Missing**

- Localization and per-app language (top table, row 1).
- Default page zoom for all sites; text-only zoom; minimum font size.
- Smart Invert: tab thumbnails, site icons and the start picture invert
  (no `accessibilityIgnoresInvertColors`).
- VoiceOver action to reorder a tab; custom rotor for the chrome; Magic Tap.
- Shortcuts for favorites, reading list, downloads, print and save.
- Low Data Mode handling. Preconnect and suggestions do not adapt.
- Assistive Access support.
- Reset settings; app feature flags.

**Partial**

- Bold Text: five chrome fonts use fixed weights (`TabCardView.swift:500,503`,
  `SiteIconView.swift:66`, `TopBand.swift:162`, `SidePane.swift:738`).
- Voice Control: no short input labels for long names such as "Close <page title>".
- RTL: mirroring code and tests exist, unreachable until an RTL language ships.
- Low Power Mode: only iCloud sync waits.

**Deliberately out**

- Themes and accent colours (`docs/ui-reference.md:274`); haptics switch
  (`FixedChoices.swift:42`); pinch to tab overview (`docs/ui-reference.md:60`).

## 11. Not possible on iOS for a third-party browser

- Web push in tabs. WKWebView has no public Push or Notification API.
- iCloud Private Relay (Safari only). `proxyConfigurations` can route through a proxy Plain
  would have to run.
- Safari's iCloud Tabs, and Safari content-blocker app extensions.
- The system "save this password" prompt and strong-password assistance (private SPI).
- Native Sign in with Apple sheet on the web.
- Safari's own Link Tracking Protection and fingerprinting switches (private API). Public
  routes exist for both, listed above.
- `beforeunload` prompt, FedCM, Payment Handler, client hints, screen capture: not in iOS WebKit.
- Installing `.mobileconfig` profiles directly.
- Inline AR Quick Look from `rel="ar"`. Download then Quick Look works.

## 12. Not verified

- Everything in section 1.
- Whether WKWebView's default selection menu in Plain shows Look Up, Translate and Search Web.
- Whether system QuickType offers contact, card and Hide My Email suggestions in Plain's fields.
- Whether Quick Look from Downloads offers Add to Wallet for `.pkpass` and adds `.ics` events.
- Whether WebKit's `interactionState` restores typed form text.
- Whether the Safe Browsing warning page shows in Plain's web views on a device.
- Whether pull to refresh fights pages that set `overscroll-behavior`.
- External display and two windows on a real Duo.
- Whether WebKit honours the system's animated-image, flashing-light and caption settings here.
- Competitor details not confirmed by a source: Chrome's shared tab groups on iOS, Firefox iOS
  `@` shortcuts, Edge app lock, Safari "Move to Profile", iOS 27 Safari additions (Notify Me,
  start-page picker) beyond press coverage.

## Method

Eight read-only auditors, one per category: address bar and navigation; tabs and profiles;
privacy and security; passwords and forms; page tools and media; bookmarks, sync and system
integration; web platform; accessibility and settings. Each built the competitor list, then
searched `Packages/PlainKit` and the docs for each feature. Where two auditors disagreed, the
code was re-read: dropping a link from another app onto the tab strip or sidebar does work
(`TabGalleryUI/TabDrag.swift:71-85`).
