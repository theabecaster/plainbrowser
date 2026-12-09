# Docs audit: what the code contradicts

Date: 2026-12-08. Code state: `dev` at abd7268e. Read-only audit. Status 2026-12-09 (branch
`docs-cleanup`): each entry is marked Fixed, Rejected or Owner decides.
Each line gives the doc, what it says, and the truth with a code reference. Delete an entry when
its doc is fixed, and delete this file when it is empty.

## 1. Fix first

- **Fixed.** **`docs/privacy.md:28` and `server/internal/web/privacy.md:28`** (public policy, kept equal by
  TestLegalCopies). Says the share extension writes to a folder, Plain sends later, and "the
  extension loads no web page and asks no server anything". Since share-send (2026-12-07) the
  extension builds the link's card itself (`Handoff.swift:740`) and seals and posts to Plain's
  server itself (`Handoff.swift:777`). Save for Later is the fallback.
- **Fixed.** **`README.md:28-30`** says "no account … no server of its own". Messages, Site Comments and
  summary reports use Plain's server. The feature list (`:8-24`) leaves out Messages, Site
  Comments, iCloud sync, AutoFill and People Nearby.
- **Fixed** (45 moved, 11 duplicates dropped, 4 kept open). **`docs/feedback.md` Open section.** 55 of the 60 Open entries have shipped to TestFlight and
  belong in Done with their build. Section 5 has the list.

## 2. Entitlement and sign-in (granted 2026-12-02)

- **Fixed.** `docs/feedback.md:604`: request "ready for the owner to submit", sites steered to passwords.
  Granted; `FixedChoices.passkeysEnabled = true` (`BrowserCore/FixedChoices.swift:399`); no
  fallback script in TestFlight (`WebEngine/WebViewPool.swift:283,298`). Left: device checks.
- **Fixed.** `docs/research/sign-in.md:19-21`: "ask Apple … until the grant". Steering applies to Plain Dev only.
- **Fixed; rejected in part:** both APIs are iOS 27.0 (`API_AVAILABLE(ios(27.0))`), and Plain uses only `autofillScriptingEnabled`. `docs/research/sign-in.md:68-71`: `willSubmitForm` and `autofillScriptingEnabled` "new in iOS
  27.2 … Plain doesn't use them". Both are iOS 27.0, and Plain uses `autofillScriptingEnabled`
  (`WebEngine/AutoFillScripts.swift:25`).
- **Fixed.** `docs/research/sign-in.md:75-77`: "no script that touches form fields … no privacy blur on
  resign". The AutoFill script reads and fills fields in every frame
  (`WebEngine/AutoFillScripts.swift:46-51`); private tabs get a shield on resign
  (`ShellUI/BrowserViewController+PrivateLock.swift:66-72`).
- **Fixed.** `docs/research/sign-in.md:117-126`: "Before the grant (this build)", pending checks.
- **Fixed** (marked superseded). `docs/decisions.md:928`: "`passkeysEnabled = false`". It is true.
- **Fixed.** `docs/decisions.md:1956` and the `Plain/Info.plist` CFBundleURLTypes comment (`:14-15`):
  receiving links waits for the entitlement.
- **Fixed.** `docs/research/intro.md:96`: `defaultBrowserPromptsEnabled` "until the entitlement lands". It is on.
- **Fixed.** `docs/plan.md:294, 315-316, 328`: entitlement pending.
- **Fixed.** Code comments: `WebEngine/SignIn.swift:11-15,122-123`, `WebEngine/WebViewPool.swift:131-132`,
  `ShellUI/BrowserViewController+SignIn.swift:8-11` ("until Apple grants").
- **Fixed.** `Plain/Plain.dev.entitlements` comment: "its passkeys and web AutoFill don't work". Only
  password AutoFill; Plain's own address and card AutoFill works in Dev.
- **Fixed.** `Plain/Plain.entitlements` comment: App Group shared "with the widget extension". Also the
  share and notification extensions.

## 3. Share extension

- **Fixed** (decision marked superseded). `project.yml:178-179` and `docs/decisions.md:8317-8324`: the extension "writes records and
  never sends". It sends (`Handoff.swift:777-860`; decision at `docs/decisions.md:12511`).
- **Fixed.** `docs/decisions.md:8332`, `docs/messages-auth.md:1112`, `Handoff.swift:688`,
  `docs/research/messages-placement.md:190`: "Sign in to Messages in Plain first." The string is
  "Open Plain and sign in to Messages to send this." (`ShareViewController.swift:425`).
- **Fixed** (docs say not built; the bug stays in feature-gap-audit). `docs/messages-storage.md:1107-1108`, `messages-placement.md:190`: the app offers saved shares
  once after sign-in. No caller of `HandoffStore.saved(nowMs:)` exists (`Handoff.swift:339`). This
  is also a bug: see `feature-gap-audit.md`, section 2.
- **Fixed.** `docs/research/messages-placement.md:181`: accepts "1 URL, text, up to 10 images, 1 video".
  Links and text only (`PlainShare/Info.plist:40-48`).
- **Fixed.** `docs/research/messages-placement.md:187-188`: the sheet says "Queued". It says "Saved. Open
  Plain to send it." (`ShareViewController.swift:598`).
- **Fixed.** `docs/research/haptics-checklist.md:100`: expects "It sends the next time you open Plain." Gone.
- **Fixed.** `docs/messages-auth.md:1121`: the extension's `webcredentials:` entitlement is "already in
  place". `PlainShare/PlainShare.entitlements` has no associated domains.

## 4. Living docs

**`docs/plan.md`** (the original build plan; about 15 code comments cite it)
- **Fixed.** `:3` "Build in progress". Mark it: original plan; the code and `decisions.md` win.
- **Fixed.** `:32-33` gallery budgets 610/750. `perf/budgets.json`: 330/410 and 315/390.
- **Fixed.** `:46` "No `CAFrameRateRange` exists yet". `SpringDriver.swift:14` sets one.
- **Fixed** (noted). `:68` TrackerRadarKit is a dependency. `Package.swift` has no remote package; GRDB is gone too.
- **Fixed** (noted). `:74-86` module list. Missing BrowserImport, CloudSync, Intelligence, Messages, MessagesCore,
  Nearby, PlainShared, PlainSQLite, Soundtrack, SystemSync, WidgetUI.
- **Fixed** (noted). `:139-143` Settings holds 4 items. It has 11 rows (`FeatureUI/SettingsView.swift:49-187`).
- **Fixed.** `:150` dark mode follows the system. There is an Appearance picker.
- **Fixed.** `:166` archive after 12h/1d/3d/7d/30d/off. `BrowserCore/Settings.swift:29-32`: 12h, 1d, 1w, never.
- **Fixed.** `:223` tab layout "Regular or Side tabs". It is above, left, right.
- **Fixed.** `:296` "On-device AI (later, optional)". Built: Summarize Page and Browse for Me.
- **Fixed.** Code citing plan rule numbers is off by one: `WebEngine/UserScripts.swift:10` (rule 6, should
  be 7), `WebEngine/EngineChoices.swift:180` (rule 5, should be 6).

**`docs/architecture.md`**
- **Fixed.** `:10-27` diagram and "the widget extension". Missing Messages, MessagesCore, CloudSync, Nearby,
  Soundtrack, and the PlainNotifications and PlainShare extensions (`project.yml:150,180`).
- **Fixed.** `:32-51` table headed "Holds today (M0)". No rows for CloudSync, Messages, MessagesCore.
- **Fixed.** `:154-161` the page menu as a UIMenu. It is the page sheet (`PageSheet` in ShellUI).
- **Fixed.** `:172-173` "An empty tab exists only while on screen". Reversed 2026-11-29
  (`docs/decisions.md:5027`).
- **Fixed.** `:545-546` the last tab closed goes to the search field. Since 2026-12-07 the list rests with
  no tabs (`docs/decisions.md:11735`).

**`docs/development.md`**
- **Fixed.** `:188` "embeds one extension". Three: PlainWidgets, PlainNotifications, PlainShare.
- **Fixed.** `:194-199` bundle id table lacks the `.notifications` and `.share` ids.

**`docs/device-matrix.md`**
- **Fixed.** `:96` "the five quick rows". Seven (`scripts/matrix.sh:9,52,78,83`).
- **Fixed.** Rows table has no `se-dark` row (`scripts/matrix.sh:72`).
- **Fixed.** `:91` Increase Contrast "left out on purpose", but rows 50-51 run it.

**`docs/state-rules.md`**
- **Fixed** (also: the first-run sentence shows on the start screen too). `:419` focus-sheet order and private rows. Unread Reading List comes right after Open Copied
  Link, and private tabs show it too (`ShellUI/BrowserViewController+AddressFocus.swift:63-78`).
- **Fixed** (deleted). `:875-966` §10 is a closed audit; every item is marked Fixed. Delete the section.

**`docs/ui-reference.md`**
- **Fixed.** `:37` lists "Pin" in tab menus. No menu has it; `TabStore.setPinned` has no caller. The link
  menu list there also lacks Open in Background, Open in New Window, Download File and the image
  items (`WebEngine/LinkMenuRules.swift:5-8`).
- **Fixed.** "About five top-level rows" while 11 are listed.

**`docs/decisions.md`** (reversed later, never marked superseded)
- **Fixed** (marked done). `:1065-1067` two values "marked TODO" in `DarkPagesEngine.swift`. It is
  `FixedChoices.darkPagesAsMadeContrast`; no TODO is left.
- **Fixed** (marked superseded). `:1944-1947` SystemSync uses GRDB's `ValueObservation`. GRDB is removed.
- **Fixed** (marked built). `:3104` "Not built here: icons in the widgets". Built (`WidgetUI/SearchWidgetView.swift:29,55`).
- **Fixed** (marked superseded). `:3328` "No Core Haptics". Soundtrack uses it since 2026-12-04 (see `:7571`).
- **Fixed** (marked superseded). `:3418-3421` private tabs "never kept"; "Not now: a Face ID lock". Reversed (`:6560`).
- **Fixed** (noted as a code gap; the fix is in feature-gap-audit). `:4726-4727` top-bar buttons keep "the Large Content Viewer, as before". No `BarButton` sets
  `showsLargeContentViewer` (`ShellUI/ButtonBar.swift:119-134`).
- **Fixed** (marked superseded). `:8529` "The post frame is not built". Built (`:8560`, `:12667`).
- **Fixed** (noted). `:11190-11191` "Plain has no public suffix list". `BrowserCore/PublicSuffixRules.swift` exists.
- **Fixed** (marked superseded). `:11653` "Recommendation, not built". The owner chose to show it (`:11662`).

**Other**
- **Fixed** (Site Comments' Return key stays unverified). `docs/messages-followups.md:28` profile photo "not sent". `profilePhotoToFriends = true`.
  `:40` hardware Return "unverified"; `ComposerReturnKeyTests` covers it.
- **Fixed.** `docs/polish-backlog.md`: buckets B1–B7 are empty headers; "Device pass (owner)" is a manual
  checklist.
- **Fixed.** `docs/research/messages-notifications.md:159`: "New message" is localized. It is a literal
  (`Messages/Notifications/NotificationPlan.swift:12,30`).
- **Fixed.** `AGENTS.md` Layout list leaves out `plan.md`, `privacy.md`, the `messages-*.md` specs and
  `polish-backlog.md`.

## 5. `docs/feedback.md` Open entries

Numbered in file order. "Not merged" in the file is wrong for every lane below.

- **Fixed** (entry 60 moved to Done too: only device checks were left). **Still open:** 1 (hidden-messages review items; `Handoff.swift:751-754`), 15 (notification
  filtering entitlement).
- **Fixed.** **Partly done:** 2 (DB write failures: core merged f1b709b3; the rest on
  `origin/write-errors-deferred`), 16 (reaction quotes merged 622a5f4d; rows still say "your
  message", `NotificationPlan.swift:244`), 60 (sign-in: only device checks remain).
- **Fixed** (19-29 were already in Done; their Open copies were dropped). **Done, move with the build:** 3 bda5d9c8 · 4 32ad794a · 5 dd1eec6d · 6 f3ad521a · 7 08357493 ·
  8-9 81c5cfd3 · 10-12 641f89f8 · 13 41ad2583 · 14 9c3e238d · 17 30f808fe · 18 eb94dc4e ·
  19 4d89f723 · 20 c0dce660 · 21 aef152af · 22 218dfe90 · 23 ca7980f1 · 24 36c325aa ·
  25 eb0ce479 · 26 c0468bf9 · 27 cf6c4a38 · 28 b215987c · 29 4309be78 · 30 edbec909 ·
  31 555e0da9 · 32-36 11cd14e4 · 37 bd1d8d31 · 38 (build 2612070453) · 39 7a369440 ·
  40 (closed, not an app bug) · 41 (`quarantine.txt` is empty) · 42 f891ff3d · 43-59 (from
  2026-11-28 to 12-03, all on main; each waits only on a device check; 59 still lists "Not
  built: a drop from outside").
- **Fixed.** `:553-568` says closing an empty field removes the new tab. Reversed 2026-11-30
  (`docs/feedback.md:510-513`, `docs/state-rules.md:163`).

## 6. Research notes

- **Fixed** (deleted). **Delete:** `messages-handoff.md` ("Nothing is built"; nothing links to it),
  `messages-phase1-build.md` (repoint the comment at `Plain/AppMessages.swift:8` first),
  `messages-ux-pass.md` (a lane report; nothing links to it).
- **Fixed** (`messages-rich-previews.md`: partly built). **Status line says "plan" or "docs only" for something shipped:** `haptics.md`, `messages.md`,
  `messages-update-intro.md`, `update-intro.md`, `messages-placement.md`,
  `messages-share-profile.md`, `share-plain.md`, `messages-rich-previews.md`.
- **Fixed.** **Verdict reads as current:** `messages-review-2026-12-05.md`, `messages-review-2026-12-06.md`
  ("not ready for TestFlight").
- **Fixed** (superseded notes). **Conclusion reversed later:** `private-mode.md:78-79,88` (violet; no Face ID lock),
  `dark-pages-optin.md` (now Page Appearance), `ios-on-mac.md:9-10` (says no pointer
  interaction and no ⌘T; both exist).
- **Fixed** (now the lead's device-pass reference). `haptics-checklist.md` is a manual Duo checklist; `docs/ui-reference.md:425` points to it.

## 7. Dead links

- **Fixed.** `research/intro-sound.md:595`: `scripts/check-soundtrack.swift` is `scripts/check-soundtrack.sh`.
- **Fixed.** `research/messages-share-profile.md:741`: `docs/messages-fixtures/plain-code-vectors.json` does
  not exist.
- **Fixed.** `research/site-comments.md:477`: the file is at `server/internal/comments/blocked-hosts.txt`.
- **Fixed.** UI tests moved to `PlainUITests/Features/` and `PlainUITests/Wide/`; old paths at
  `decisions.md:3264,5219`, `research/haptics.md:599,602`,
  `research/site-comments-design.md:41`, `research/strip-collapse.md:322`.
- **Fixed.** `research/cookie-banners.md:53`: "docs/api.md" is autoconsent's, not this repo's.

## 8. For the owner to decide

- **Owner decides** (not changed). **Process rules against later instructions.** `AGENTS.md`, `docs/workflow.md:34,37`,
  `docs/testing.md:27` and `docs/development.md:357` say `perf-ab.sh origin/dev` blocks a merge.
  `docs/workflow.md:7,34,37` and `docs/device-matrix.md:131-150` have the lead install on the Duo.
  `docs/workflow.md:3` allows 3 review rounds. No rule doc names the `perf-baseline` tag or the
  spare test phone.
- **Owner decides** (not changed). **Machine names in committed docs** (AGENTS.md forbids it): 20 files, most in `decisions.md`,
  `research/perf-pass-3.md`, `development.md`, `app-review-guide.md`, `research/sim-accuracy.md`.

## 9. Not covered

The eight `messages-*.md` specs, the App Store docs, `ui-motion.md`, `terms.md`,
`Brand/identity.md`, the body of most research notes, `decisions.md` beyond keyword hits, and the
Done section of `feedback.md`.
