# Feature gap audit: Plain against other mobile browsers

Date: 2026-12-08. Code state: `dev` at abd7268e, re-checked against the code.

What a user gets from Safari, Chrome, Firefox, Brave, Edge, Arc Search, Orion, Vivaldi,
DuckDuckGo, Opera or Samsung Internet that Plain does not give.

**Second pass.** The first pass ran on a checkout about 40 commits behind `origin/dev` and took
some statuses from docs that were out of date. It wrongly listed as missing: address and card
AutoFill, the share extension, Add to Wallet, the what's-new screen, auto-reload on reconnect, and
it raised an Apple Pay risk that rests on a WebKit rule removed in 2022. Every row below was
re-checked against the code by a second set of auditors. Section 13 lists what was already there.

## How to read this

- **Missing**: no code for it, and no decision against it.
- **Partial**: some of it exists. The row says what is left.
- **Deliberately out**: a decision rejects it. Listed so the choice can be looked at again.
- **Not possible**: iOS gives a third-party WKWebView browser no public way to do it.
- Paths are under `Packages/PlainKit/Sources/` unless they start with `docs/`, `Plain/` or
  `PlainShare/`.
- Status rests on code reading. Nothing here was run on a device or simulator.

## 1. Check on a device

| Item | State in code | How to settle it |
|---|---|---|
| Apple Pay | Likely works. WebKit removed the block on Apple Pay with injected scripts in 2022 (bug 236254). In TestFlight no page-world script runs by default; all of Plain's scripts are in isolated worlds except the access watch (only while camera, microphone or location is off for Plain). The repo holds no Apple Pay test. | TestFlight build, a Wallet card: open `applepaydemo.apple.com`, expect the button and `ApplePaySession.canMakePayments()` true, tap it, cancel. Repeat with a Payment Request checkout. |
| Password AutoFill, passkeys, one-time codes | On in TestFlight: `FixedChoices.passkeysEnabled = true` (`BrowserCore/FixedChoices.swift:399`), no fallback script when entitled (`WebEngine/WebViewPool.swift:283,298`). Plain Dev is signed without the entitlement and uses the fallback. The owner reports both work. | Close `docs/feedback.md:604` once confirmed. |
| Password AutoFill in a private tab | Face ID makes the scene resign active, which raises the private shield (`ShellUI/BrowserViewController+PrivateLock.swift:66-72`). Apple says a cover on resign can break a Face ID fill. | Fill a saved password in a private tab. |
| Accept-Language | The app declares only English. `navigator.language` most likely follows the phone's language list (WebKit reads `CFLocaleCopyPreferredLanguages`). Whether the HTTP header is narrowed to English is unknown. WebKit has no public language setting. | Load a header echo page on a simulator set to Spanish first. |
| Full Keyboard Access | No focus API is used. Cards and rows are accessibility elements, so some of it may work. | Tab through the chrome with Full Keyboard Access on. |

## 2. Confirmed broken

| Item | Evidence | Fix |
|---|---|---|
| Large Content Viewer on the bar | `ShellUI/ButtonBar.swift:134` adds the interaction, but no `BarButton` sets `showsLargeContentViewer`, and the SDK header says it defaults to NO. Back, Forward, Messages, Tabs, New Tab and More show nothing on a long press, on the phone bar and the top bar. In the pill only Messages and Site Comments have it (`ShellUI/AddressPill.swift:706-712`); Reload, Page Appearance, Copy Link and the address text do not. Also missing: strip close, card close, side-pane close and expand, the profile button. | Set the flag and a title per button. |
| Share sheet, signed out | `PlainShare` offers Save for Later, which writes a record (`Handoff.swift:243-245`) that no app code reads: `HandoffStore.saved(nowMs:)` (`Handoff.swift:339`) has no caller. Records are pruned after 7 days. The share is lost. | Read the saved records after sign-in, or give signed-out users something that works (Reading List). |

## 3. Top gaps

| # | Gap | Who has it | Size | Note |
|---|---|---|---|---|
| 1 | Localization | Everyone (40–100 languages) | large | English only. About 866 `String(localized:)` calls, but menus, bar buttons, key commands, the gallery bar, notifications and all of `PlainShare` are hard-coded. No string catalog. One `en.lproj` with a single push key. Also the proper fix for Accept-Language, and it unlocks the RTL layout code and per-app language. |
| 2 | Share extension saves nothing | Chrome, Firefox, Edge, Brave | medium | `PlainShare` sends a link or text into a Messages chat, inside the sheet. No Add to Reading List, no Add to Favorites, no images or files. Signed out it does nothing useful (section 2). |
| 3 | Add to Home Screen | Safari, Chrome, Edge, Firefox, DDG | small | The share sheet passes a URL item only (`ShellUI/BrowserViewController.swift:2357-2372`). It needs the tab's `WKWebView` or `SFAddToHomeScreenActivityItem`. |
| 4 | Listen to Page | Safari, Edge, Samsung, Opera | medium | Done (2026-12-09): the page sheet's row and the pill's glyph (docs/decisions.md, "Listen to Page"). |
| 5 | Link tracking parameters | Safari, Brave, Firefox, DDG | small | Done (2026-12-09, web-content-fixes): copied and shared links drop click ids, campaign tags and share ids; links from other apps and typed addresses load without click ids. A page's own links are left as written (docs/decisions.md, "Link tracking parameters"). |
| 6 | Inline completion in the address field | Safari, Chrome, Firefox, Edge, Brave | medium | Done (2026-12-09; docs/decisions.md, "Inline completion in the address field"). |
| 7 | Default page zoom for all sites | Safari, Chrome Android, Samsung, Edge | small | Per site only; falls back to 100% (`WebEngine/WebViewPool.swift:1280-1300`). |
| 8 | Calendar, contact and AR files | Safari, Chrome | small each | Done (2026-12-09, web-content-fixes): Add to Calendar, New Contact and AR Quick Look sheets (docs/decisions.md, "Calendar, contact and AR files"). |
| 9 | Phone numbers and addresses are not tappable | Safari | one line | Done (2026-12-09, web-content-fixes): phone numbers, addresses, dates and flights (docs/decisions.md, "Phone numbers and addresses in pages"). |
| 10 | Image long-press menu | Safari, Chrome | small | Done where public API allows (2026-12-09, web-content-fixes): a lone picture gets WebKit's menu (Share, Save to Photos, Copy, Copy Subject, Look Up); a linked picture adds Copy Subject and Look Up when found. Open Image in New Tab needs private API (docs/decisions.md, "The image menu"). |
| 11 | Silent popup blocking | Chrome, Firefox, Edge | medium | Built (2026-12-09, branch `popup-notice`): one notice per page load with Open, and Allow Pop-ups per site (docs/decisions.md, "Pop-ups"). Adds a page-world script: include it in the Apple Pay device check (section 1). |
| 12 | Save-password offer | Safari, Chrome, Firefox, Edge | large | Deliberately out (`docs/decisions.md:922-927`, `FixedChoices.swift:400-406`). Corrected 2026-12-09: since iOS 26.2 an entitled browser can hand a password to the user's own manager (`ASCredentialDataManager.save`), so a store of Plain's own is one of two ways, not the only one (docs/research/passwords-design.md §0). Plain's AutoFill script already sees sent forms. |
| 13 | Half-built tab features | Safari, Chrome | small each | Pinned tabs: model, ordering and the Close All rule exist (`BrowserCore/TabStore.swift:666`), no Pin action anywhere. Audio: `Tab.isPlayingAudibly` is tracked, no indicator. Recently closed: 25 batches kept, the focus sheet shows 2, no full list. |
| 14 | Per-site website data | Safari, Chrome, Firefox, Edge | small | No `fetchDataRecords`; only an all-time wipe (`WebEngine/AppWebsiteData.swift:155-165`). |
| 15 | QR scanner for links | Chrome, Firefox, Edge, Brave, Opera, DDG | small | A scanner exists for Messages friend codes (`FeatureUI/Passport/PassportScanner.swift`); other codes get "Not a Plain code." by choice. It can be reused. |
| 16 | Export | Safari, Chrome, Firefox, Edge | small–medium | Import only. |
| 17 | Report a broken site | Firefox, Edge, Brave, DDG | small | Blocking can be turned off per site; nothing reports the breakage. |
| 18 | Camera and microphone indicator | Safari, Chrome Android | small | Capture state is tracked (`WebEngine/WebViewPool.swift:2552-2562`), nothing shows it. Public stop API: `setCameraCaptureState`, `setMicrophoneCaptureState`. |
| 19 | Home Screen quick actions | Every major browser | trivial | No `UIApplicationShortcutItem`. |
| 20 | YouTube ads and scriptlets | Brave, Orion, AdGuard | large, ongoing | Rule lists cannot do it. |
| 21 | Ask about this page | Chrome, Edge, Brave, Opera | medium | Summarize works on articles; Browse for Me answers searches. Nothing answers questions about the open page. |
| 22 | Fingerprinting protection | Safari (default since iOS 26), Brave, Firefox | medium | |

## 4. Address bar, search and navigation

**Missing**

- Fill arrow on a suggestion; remove a history suggestion.
- Recent search queries on focus.
- Calculator and unit answers; top-hit preload; "On This Page" row.
- Search the selected page text (no `buildMenu` override).
- Visual Look Up and search by image.
- Per-query engine, `@tabs` / `@history`, keyword search, OpenSearch discovery.
- Separate search engine for private tabs.
- ⌘-click and middle-click (`WebEngine/TabWebViewHandler.swift:32` never reads `modifierFlags`).
- Certificate details (`WebEngine/EngineProtocols.swift:209-216`, trust unused).
- HTTPS-only with a warning page. Plain already tries HTTPS first and falls back silently
  (`WebEngine/WebViewPool.swift:392`).
- Warning for ASCII lookalike domains. Unicode lookalikes cannot show: the pill always prints the
  `xn--` form (`BrowserCore/HostDisplay.swift:52`, `docs/decisions.md:12960-12969`).
- Shared with You; news feed; overscroll actions.

**Partial**

- Custom search engines: one only (`BrowserCore/SearchEngine.swift:134`).
- Paste and Go: "Open Copied Link" for URLs only.
- Reload without content blockers: only the sticky per-site switch.
- Single-word hosts (`nas:8080`, `router`) become searches (`BrowserCore/AddressBarInput.swift:43-71`).
  Mistyped dotted hosts do get a Did You Mean page.
- Internal pages: `about:blank` only.
- Frequently visited: the 4 newest pages, not the most visited.
- Other-device tabs: in the tabs menus only.
- Hardware keys: no arrows through suggestions, no Tab to accept, no ⌘Return.
- Link menu: no Add to Reading List or Favorites, no Copy Link Text, no Send in Plain.
- URL keyboard: no accessory row.
- A page that failed offline reloads when the network returns only if it is on screen.

**Deliberately out**

- Top/bottom bar choice on phones (`docs/decisions.md:1569-1575`, `docs/plan.md:153`).
  Owner confirmed 2026-12-08: it stays.
- Suggestions switch, start page background and section toggles (`docs/plan.md:153-155`).
- Privacy Report card on the start page (`docs/decisions.md:2096-2100`).
- "Open in App" banner (`docs/decisions.md:7729-7730`).

## 5. Tabs, windows and profiles

**Missing**

- Select several tabs to close, share, bookmark or move.
- Send a tab to another of your devices; close a tab on another device.
- Sort tabs; mute a tab; duplicate; close tabs to the right; close duplicates; rename.
- Move a tab to another profile.
- Bookmark all tabs; copy all links.
- Add to Favorites or Read Later from a tab card.
- Fire button; whole-app lock.

**Partial**

- Pinned tabs, audio indicator, recently closed list (section 3, row 13).
- Drag a tab to another window opens a copy (`TabGalleryUI/TabDrag.swift:5-9`).
- Shortcuts actions: no Close Tab, Close All, Get Open Tabs or Switch Profile.
- No compact list of tabs on a phone.

**Deliberately out**

- Tab groups (`docs/decisions.md:2321-2330`).
- Tab count badge (`docs/state-rules.md:142`).
- Closing private tabs on exit (`FixedChoices.swift:1663-1668`).

## 6. Privacy and security

**Missing**

- Global Privacy Control (`WKWebpagePreferences.globalPrivacyControlEnabled`, iOS 27).
- Fingerprinting protection.
- Filter list updates between app releases (lists are bundled).
- Scriptlets, procedural cosmetic rules, YouTube ad handling.
- Per-site data viewer and delete; forget this site; delete one site's history.
- Social embed blocking; AMP bypass; redirect-tracker skipping.
- Download confirmation; malicious-download warning.
- Proxy or VPN, Tor, encrypted DNS setting.
- JavaScript off, block all cookies, Do Not Track.
- Email aliases; managed configuration; forced safe search; filter list choice.

**Partial**

- Clear by time range: history only (`FeatureUI/HistoryView.swift:104-105`); website data is
  all-time (`WebEngine/AppWebsiteData.swift:162`).
- Permissions: changeable only on the site itself; no list across sites.
- Private tabs share one ephemeral store (`WebEngine/WebViewPool.swift:1734-1740`).
- App switcher cover: private tabs only.
- Password on HTTP: warned for Basic auth, not for form fields.
- Security details: "Not Secure" only.

**Deliberately out**

- Global blocking switch (`FixedChoices.swift:26-29`).

## 7. Passwords, forms and payments

**Missing**

- Form history (values typed before).
- Client certificates (`BrowserCore/LoadFailure.swift:103-106`).
- Legacy TLS warn-and-continue.
- Price tracking, coupons, order tracking.

**Partial**

- HTTP auth credentials last for the session only
  (`ShellUI/BrowserViewController+EngineHost.swift:111`).
- A live reload of a form result resends with no question (`WebEngine/WebViewPool.swift:1153-1170`).
- Typed form text is tracked, but the code that discards background tabs does not read it.

**Deliberately out**

- Save-password offer, strong-password suggestion, own password store (section 3, row 12).

## 8. Page tools, reading, media and downloads

**Missing**

- Listen to Page (done on branch `listen-to-page`, 2026-12-09).
- Ask about this page; summaries of non-article pages.
- Always or never translate a language; translation inside iframes.
- Reader: automatic per site, table of contents.
- Highlights and data detectors.
- Image menu items (section 3, row 10); Live Text on images; image viewer.
- Copy link to highlight.
- Download pause, location choice, auto-clear; download-finished notification.
- Calendar, Contacts and AR hand-off.
- Per-site autoplay; inline playback speed; Video Viewer.
- Background video playback, media playlist, video download (terms and App Review risk).
- QR code for a page; RSS detection; Smart App Banners; inline App Store sheet.
- Web Inspector in release builds (`WebEngine/WebViewPool.swift:608-610`, DEBUG only).
- View source; user-agent switcher.
- Notify Me; minimum font size; data saver.

**Partial**

- Reader has no button in the pill; it is a page-sheet tile.
- Summarize: articles only, Apple Intelligence devices only.
- Downloads stop soon after the app leaves the foreground (`WebEngine/EngineAsync.swift:36-50`).
- PDF: WebKit's view only.
- Night dimming: Dark Pages exists, dimming does not.

**Deliberately out**

- Reader fonts and themes (`docs/decisions.md:284`, `:309-310`).
- Web archive (`docs/decisions.md:2115-2120`); download resume (`docs/decisions.md:6119-6123`);
  global desktop mode (`FixedChoices.swift:415-423`).

## 9. Bookmarks, history, sync and iOS integration

**Missing**

- A share extension that saves or opens; action extension.
- Home Screen quick actions.
- Export.
- Sync to non-Apple devices; sync of settings and per-site choices.
- Live Activities; Focus filter per profile.
- Shortcuts: page contents, run JavaScript, add to Reading List.
- Spotlight for open tabs and the reading list.
- Favorites: edit URL, search, multi-select, sort; favorites bar on wide screens.
- Full-text history search.
- Rating prompt; Firefox import; MetricKit; a Mac Catalyst build.

**Partial**

- Widgets: one Search widget and two Control Center controls.
- Help: a Support link only.

**Deliberately out**

- Bookmark folders (`FixedChoices.swift:828`, `docs/decisions.md:2109-2112`).
- Sync UI and switches (`docs/decisions.md:7353`, `:7417`).
- Spotlight history (`FixedChoices.swift:1647`); Siri donations (`docs/decisions.md:1955-1956`);
  App Intent entities (`docs/decisions.md:1937-1939`).

## 10. Web platform and extensions

**Missing**

- Userscripts and userstyles.
- Camera and microphone indicator and stop control.
- Instant-back hook, input suggestions (iOS 26); form-submit hook (iOS 27).
- Proxy configuration for users; `javascript:` bookmarklets.
- Web Bluetooth: blocked by rule. `Plain/Info.plist:111-113` says never to add a Bluetooth usage
  string, because WebKit then turns off page scripts.

**Partial**

- Toolbar tint uses `underPageBackgroundColor`, not `theme-color`.
- Lockdown Mode: no per-site exclusion.
- Negotiate/Kerberos: system default only.

**Deliberately out**

- Web extensions (deferred, `docs/plan.md:318`).

## 11. Accessibility, input and settings

**Missing**

- Localization and per-app language.
- Default page zoom; text-only zoom; minimum font size.
- Smart Invert (no `accessibilityIgnoresInvertColors`).
- VoiceOver reorder action; custom rotor; Magic Tap; Voice Control short labels.
- Low Data Mode for browsing.
- Assistive Access; reset settings.

**Partial**

- Large Content Viewer (section 2).
- Bold Text: fixed weights at `TabGalleryUI/TabCardView.swift:531,534`,
  `TabGalleryUI/SiteIconView.swift:66`, `ShellUI/TopBand.swift:132,162`, `ShellUI/SidePane.swift:779`.
- Shortcuts: no keys to show favorites, reading list or downloads; no ⌘P or ⌘S.
- RTL: mirroring code exists, unreachable in an English-only app.
- Low Power Mode: sync, short titles and intro haptics adapt; preconnect and thumbnails do not.

**Deliberately out**

- Haptics switch (`FixedChoices.swift:41-44`).
- Pinch to tab overview: replaced by pinch to summarize (`docs/decisions.md:3778`).

## 12. Not possible on iOS for a third-party browser

- Web push in tabs.
- iCloud Private Relay; Safari's iCloud Tabs; Safari content-blocker extensions.
- The system's own save-password prompt on a sent form, and strong-password assistance (an entitled browser can ask iOS to save a password itself since iOS 26.2: docs/research/passwords-design.md §0).
- Native Sign in with Apple sheet on the web.
- Safari's own link-tracking and fingerprinting switches (public routes exist, listed above).
- `beforeunload` prompt, FedCM, Payment Handler, client hints, screen capture.
- Installing `.mobileconfig` profiles directly; inline AR from `rel="ar"`.
- Opening the app from its own share extension.

## 13. Already there (the first pass got these wrong)

- **Address and card AutoFill.** Addresses and cards in the Keychain, a capsule over the keyboard,
  an offer to save after a sent form, card scan, Settings › AutoFill (`BrowserCore/AutoFill/`,
  `ShellUI/BrowserViewController+AutoFill.swift`, `Storage/AutoFillStore.swift`).
- **Share extension** that sends to a chat without opening Plain (`PlainShare/`).
- **Add to Wallet** for passes (`WebEngine/WalletPasses.swift`).
- **What's-new screen** (`FeatureUI/Intro/UpdateIntros.swift`).
- **Reload when the network returns**, for the page on screen (`WebEngine/SystemAccessMonitor.swift:146`).
- **Did You Mean** for mistyped hosts (`BrowserCore/HostCorrection.swift`).
- **Save as PDF and Print** in the share sheet, Reader-aware.
- **Privacy, Terms and Support** rows in About.
- **Notifications** for Messages (`PlainNotifications/`).
- **Punycode** always shown in ASCII, by decision.

## 14. Not verified

- Section 1.
- Whether WKWebView's default selection menu shows Look Up, Translate and Search Web.
- Whether Quick Look from Downloads offers Add to Calendar, Add Contact and AR.
- Whether Add to Home Screen from a third-party browser needs more than the web-browser entitlement.
- Whether iOS shows its own save-password prompt for entitled browsers.
- Whether system bar items on the Duo's vertical bar show the Large Content Viewer by themselves.
- Competitor details taken from memory rather than a source.

## Method

Two passes, each of read-only auditors split by category. The first built the competitor list and
searched the code. The second re-checked every row against `dev` at abd7268e, code over docs, and
reported the doc statements the code contradicts; those are tracked separately.
